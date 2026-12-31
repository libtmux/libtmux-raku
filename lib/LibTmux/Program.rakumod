use v6.d;

#| Value-only handle for one program this library started in a session it created.
unit class LibTmux::Program;

use NativeCall;
use LibTmux::Types;
use LibTmux::Exceptions;
use LibTmux::Command :DEFAULT, :internals;
use LibTmux::Engine;
use LibTmux::Transport;
use LibTmux::Format;
use LibTmux::Operations;
use LibTmux::Model;

#| How a program ended; exactly one of the two values is defined.
class Exit {
    #| Status of a normal exit; undefined when a signal ended the program.
    has Int $.exitcode;
    #| Number of the signal that ended the program; undefined after a normal exit.
    has Int $.signal;
}

#| Bytes read from the program's pane inside a line bound and a byte bound.
class Output {
    #| Newest history and screen text as tmux renders it in UTF-8, one line for each line written.
    has Blob:D $.bytes is required;
    #| Whether the pane held lines or bytes older than the ones in C<bytes>.
    has Bool:D $.truncated = False;
}

#| What one complete run reports once its session has been removed.
class Completion {
    #| How the program ended.
    has Exit:D $.exit is required;
    #| What the pane held when the program ended.
    has Output:D $.output is required;
}

my class PollEvent is repr('CStruct') {
    has int32 $.fd is rw;
    has int16 $.events is rw = 1;
    has int16 $.revents is rw;
}
sub pidfd_open(int32, uint32 --> int32) is native { * }
sub pidfd_send_signal(int32, int32, Pointer, uint32 --> int32) is native { * }
sub poll(Pointer, size_t, int32 --> int32) is native { * }
sub native-close(int32 --> int32) is native is symbol('close') { * }
sub errno-location(--> Pointer[int32]) is native is symbol('__errno_location') { * }
my constant ESRCH = 3;

sub signal-number(Str:D $text --> Int:D) {
    return $text.Int if $text ~~ /^ <[0..9]>+ $/;
    # tmux prints a number on Linux and a sys_signame entry such as TERM elsewhere.
    my $known = Signal.enums{'SIG' ~ $text.uc.subst(/^ 'SIG'/, '')};
    X::LibTmux::Decode.new(:schema<program-exit>, :field<dead-signal>,
        :message("Unknown signal name $text")).throw unless $known.defined;
    $known.Int
}

#| Read pane_dead_status and pane_dead_signal; undefined until tmux records either.
sub program-exit(Int $status, Str $signal --> Exit) is export(:internals) {
    return Exit.new(:signal(signal-number($signal))) if $signal.defined;
    return Exit.new(:exitcode($status)) if $status.defined;
    Exit
}

#| Keep the newest lines and bytes of one capture and say whether any were dropped.
#| C<:older> says the pane holds rows above the capture, so its first line may be the end of one.
sub bounded-output(Blob:D $captured, Positive:D $max-lines, Positive:D $max-bytes,
                   Bool:D :$older = False --> Output:D) is export(:internals) {
    my @lines = $captured.decode('latin1').split("\n");
    # A capture pads the screen with empty lines below the last one written.
    @lines.pop while @lines && !@lines[*-1].chars;
    @lines.shift if $older && @lines;
    my $truncated = $older || @lines.elems > $max-lines;
    @lines = @lines.tail($max-lines) if @lines.elems > $max-lines;
    my $bytes = Blob.new((@lines.map(* ~ "\n").join).encode('latin1').list);
    if $bytes.elems > $max-bytes {
        $bytes = $bytes.subbuf($bytes.elems - $max-bytes);
        $truncated = True;
    }
    Output.new(:$bytes, :$truncated)
}

# Whether tmux has collected the program. Until it has, no other process can get its PID.
sub collected($row --> Bool:D) {
    $row.value('dead-status').defined || $row.value('dead-signal').defined
}

# The pane option names the program's PID, and 0 once the pane has been respawned.
my constant PROGRAM-OPTION = '@libtmux-program';
# Whether a pane still holds what its start put there, for tmux to answer. From 3.8 tmux
# names no process once a program has ended or closed its terminal; the option then decides.
my constant HOLDS = '#{||:#{==:NOTED,},#{||:#{==:NOTED,#{pane_pid}},#{&&:#{==:#{pane_pid},},#{!=:NOTED,0}}}}'
    .subst('NOTED', '#{' ~ PROGRAM-OPTION ~ '}', :g);

#| Commands that tie a pane to the program running in it; a start sends them in one list with
#| its respawn. The pane-created hook runs at any later one; it is new in 3.8, and older
#| releases always name the process. An empty pane-died hook keeps a global one off the pane.
sub hold-program(PaneId:D $pane --> List:D) is export(:internals) {
    my &option = -> *@rest { Invocation.new(:argv(['set-option', '-p', |@rest])) };
    (option('-F', '-t', $pane, PROGRAM-OPTION, '#{pane_pid}'),
     option('-q', '-t', $pane, 'pane-created', option('-t', $pane, PROGRAM-OPTION, '0').source),
     option('-t', $pane, 'pane-died', '')).List
}

#| Captured connection settings; retaining them owns no process.
has Endpoint:D $.endpoint is required;
#| Captured daemon identity used to reject the handle after a replacement.
has Incarnation:D $.incarnation is required;
#| Session the start created; C<close> removes it unless something else was added to it.
has SessionId:D $.session-id is required;
#| Pane the start created, which holds the program.
has PaneId:D $.pane-id is required;
#| Process ID of the program, as tmux gave it when it started the program.
has Positive $.pid;

method !gate(Str:D $method --> Nil) {
    # The class that declares the method is the one the registry names, also in a subclass.
    require-api(operation-capabilities($!incarnation), ::?CLASS.^name ~ '.' ~ $method);
}

method !with-runtime(&body) {
    my $runtime = Runtime.new(:endpoint($!endpoint));
    LEAVE $runtime.close if $runtime.defined;
    body($runtime)
}

# FORMAT that is true for the program's pane, and only while it holds the program.
method !held(--> Str:D) { '#{&&:#{==:#{pane_id},' ~ $!pane-id ~ '},' ~ HOLDS ~ '}' }

# One value of the program's pane, or Nil once the pane no longer exists. A pane that has
# been respawned is refused.
method !value(Runtime:D $runtime, Str:D $format, Cancellation :$cancel = Cancellation) {
    # A window linked to a second session is listed twice.
    my $said = $runtime.execute(Invocation.new(:argv([
        'list-panes', '-a', '-f', '#{==:#{pane_id},' ~ $!pane-id ~ '}', '-F', HOLDS ~ '/' ~ $format,
    ])), :incarnation($!incarnation), :$cancel).stdout.decode('utf8-c8').lines[0];
    return Nil unless $said.defined;
    X::LibTmux::StaleReference.new(
        :message('The pane of this program was respawned and holds another one')).throw
        unless $said.starts-with('1/');
    $said.substr(2)
}

# The pane's row, or Nil once the pane no longer exists.
method !row(Runtime:D $runtime, Cancellation :$cancel = Cancellation) {
    my $projection = Projection.new(:entity<pane>,
        :fields<id dead dead-status dead-signal pid>,
        :capabilities(operation-capabilities($!incarnation)));
    my @rows = $runtime.read($projection, Invocation.new(:argv([
        'list-panes', '-a', '-f', self!held,
    ])), :incarnation($!incarnation), :$cancel);
    return @rows[0] if @rows;
    # The pane is gone, or it was respawned, which this read refuses.
    self!value($runtime, '', :$cancel);
    Nil
}

method !present(Runtime:D $runtime, Cancellation :$cancel = Cancellation) {
    my $row = self!row($runtime, :$cancel);
    X::LibTmux::Cardinality.new(:entity<pane>, :count(0),
        :message('The pane of this program no longer exists')).throw unless $row.defined;
    $row
}

# A descriptor for the running program, or -1 when it has already exited.
method !pidfd(Runtime:D $runtime, $row --> Int:D) {
    return -1 if collected($row);
    my $pid = $!pid // $row.value('pid');
    X::LibTmux::Command.new(:kind<process>, :outcome(NotStarted),
        :message('tmux does not say which process the running program is')).throw
        unless $pid.defined;
    my $fd = pidfd_open($pid, 0);
    if $fd < 0 {
        # Only "no such process" means the program ended. The number is read at once,
        # on the thread that made the call.
        my $errno = errno-location().deref;
        return -1 if $errno == ESRCH;
        X::LibTmux::Command.new(:kind<process>, :outcome(NotStarted), :$pid,
            :message("The running program could not be opened: pidfd_open failed with errno $errno")).throw;
    }
    {
        # A program tmux had not collected by now proves the descriptor is not a recycled PID.
        my $running = False;
        LEAVE native-close($fd) unless $running;
        my $after = self!present($runtime);
        $running = !collected($after) && ($after.value('pid') // $pid) == $pid;
        $running ?? $fd !! -1
    }
}

#| A value-only reference to the program's pane, for input and raw commands; no I/O.
method pane(--> PaneRef:D) {
    PaneRef.new(:endpoint($!endpoint), :incarnation($!incarnation), :id($!pane-id))
}

#| Poll until the program has ended. A timeout or cancellation leaves it running.
method wait(Mu :$timeout-ms = Int, Cancellation :$cancel = Cancellation --> Exit:D) is single-operation {
    invalid-argument('timeout-ms must be a positive integer when supplied')
        unless $timeout-ms === Int || $timeout-ms ~~ Positive:D;
    self!gate('wait');
    my $deadline = $timeout-ms.defined ?? now + $timeout-ms / 1000 !! Instant;
    self!with-runtime(-> $runtime {
        my Exit $exit;
        my $delay = 0.01;
        until $exit.defined {
            X::LibTmux::Command.new(:kind<cancelled>, :outcome(NotStarted),
                :message('The wait was cancelled; the program was left running')).throw
                if $cancel.defined && $cancel.cancelled;
            my $row = self!present($runtime, :$cancel);
            # tmux can know how the program ended before it has read the rest of the output;
            # it marks the pane dead after both.
            $exit = program-exit($row.value('dead-status') // Int, $row.value('dead-signal') // Str)
                if $row.value('dead');
            last if $exit.defined;
            my $left = $deadline.defined ?? $deadline - now !! Inf;
            X::LibTmux::Command.new(:kind<timeout>, :outcome(NotStarted),
                :message('The program had not ended at the wait deadline; it was left running')).throw
                unless $left > 0;
            my $pause = Promise.in(min($delay, $left));
            await $cancel.defined ?? Promise.anyof($pause, $cancel.when-cancelled) !! $pause;
            $delay = min($delay * 2, 0.1);
        }
        $exit
    })
}

# Rows of history the program's pane holds above its screen.
method !history-rows(Runtime:D $runtime --> Int:D) {
    my $rows = self!value($runtime, '#{history_size}');
    X::LibTmux::Cardinality.new(:entity<pane>, :count(0),
        :message('The pane of this program no longer exists')).throw unless $rows.defined;
    $rows.Int
}

#| Read the newest lines the pane holds; empty lines below the last written one are left out.
method capture(Positive:D :$max-lines = 2000,
               Positive:D :$max-bytes = 1024 * 1024 --> Output:D) is single-operation {
    self!gate('capture');
    self!with-runtime(-> $runtime {
        # One row more than the bound. tmux reads a start below -2**31 as no history at all.
        my $rows = min($max-lines + 1, 2 ** 31);
        my $captured = $runtime.execute(Invocation.new(:argv([
            'capture-pane', '-p', '-J', '-t', $!pane-id, '-S', (-$rows).Str,
        ])), :incarnation($!incarnation)).stdout;
        # Rows above the capture may hold the start of its first line. The count is read
        # afterwards, so rows a running program added in between only make this say so.
        bounded-output($captured, $max-lines, $max-bytes,
            :older(self!history-rows($runtime) > $rows))
    })
}

#| Send one signal to the running program; False means it had already ended. A running
#| program that cannot be opened is an X::LibTmux::Command of kind C<process>, and a pane
#| that was respawned is an X::LibTmux::StaleReference.
method terminate(Int:D :$signal = SIGTERM --> Bool:D) is single-operation {
    invalid-argument('signal must be a signal number from 1 through 64')
        unless $signal !~~ Bool && 1 <= $signal <= 64;
    self!gate('terminate');
    self!with-runtime(-> $runtime {
        my $fd = self!pidfd($runtime, self!present($runtime));
        if $fd < 0 { False } else {
            LEAVE native-close($fd);
            X::LibTmux::Command.new(:kind<exit>, :outcome(Failed),
                :message("Signal $signal could not be sent to the program")).throw
                unless pidfd_send_signal($fd, $signal.Int, Pointer, 0) == 0;
            True
        }
    })
}

#| Remove the pane the start created and see the program end. A second call does nothing.
method close(--> Nil) is single-operation {
    self!gate('close');
    self!with-runtime(-> $runtime {
        my $row = self!row($runtime);
        if $row.defined {
            my $fd = -1;
            my $unwatched;
            # A running program that cannot be opened still loses its pane.
            {
                $fd = self!pidfd($runtime, $row);
                CATCH {
                    # Its daemon was replaced, its pane was respawned, or the pane is gone.
                    when X::LibTmux::StaleReference | X::LibTmux::Cardinality { .rethrow }
                    default { $unwatched = $_ }
                }
            }
            LEAVE native-close($fd) if $fd >= 0;
            # tmux checks and removes in one step, so a pane respawned until then stays.
            $runtime.execute(Invocation.new(:argv(['if-shell', '-F', '-t', $!pane-id, self!held,
                Invocation.new(:argv(['kill-pane', '-t', $!pane-id])).source])),
                :incarnation($!incarnation), :!check);
            X::LibTmux::Command.new(:kind<cleanup>, :outcome(Failed),
                :message('The pane of this program could not be removed')).throw
                if self!row($runtime).defined;
            X::LibTmux::Command.new(:kind<cleanup>, :outcome(Indeterminate),
                :pid($!pid // Int), :cause($unwatched),
                :message('The pane was removed, but the program could not be watched to its end: '
                    ~ $unwatched.message)).throw if $unwatched.defined;
            if $fd >= 0 {
                # Closing the terminal hangs the program up; one that ignores that is killed.
                my $event = PollEvent.new(:fd($fd));
                my $ended = -> $ms { poll(nativecast(Pointer, $event), 1, $ms) == 1 };
                unless $ended(1000) {
                    pidfd_send_signal($fd, SIGKILL.Int, Pointer, 0);
                    X::LibTmux::Command.new(:kind<cleanup>, :outcome(Indeterminate),
                        :pid($!pid // $row.value('pid') // Int),
                        :message('The program did not end after its pane was removed')).throw
                        unless $ended(1000);
                }
            }
        }
        # A stopped daemon took the pane with it, and a pane that is gone or was respawned
        # is not this program's to remove.
        CATCH { when X::LibTmux::StaleReference | X::LibTmux::Cardinality { } }
    });
    Nil
}

=begin pod
=head1 What is on here

A Program names one program in one daemon incarnation and holds no process and
no descriptor. C<Server.start-program> creates a detached session for it and
returns this handle, and C<Server.run-program> does the whole run in one call.
A method that talks to tmux opens a short-lived client and closes it.

C<pid> is the program's process ID. Once something else has respawned the pane,
with another program or with the same one, C<wait>, C<capture> and
C<terminate> throw an X::LibTmux::StaleReference, and C<close> leaves the pane
and what runs in it alone. That also holds after the new program has ended.

To tell, a start sets the option C<@libtmux-program> on its pane and, from tmux
3.8, a C<pane-created> hook. It also gives the pane an empty C<pane-died> hook,
so a global C<pane-died> hook, such as one that respawns panes, does not run
for it. One case is left on tmux 3.8 and newer: when a hook respawns the pane,
other than an C<after-> hook, that is not seen once the new program has ended.

B<The tmux it needs.> The program run needs tmux 3.7 or newer. On an older
daemon the Server methods create nothing, and C<wait>, C<capture>,
C<terminate> and C<close> send no command; each throws X::LibTmux::Unsupported.

B<Waiting for the end.> C<wait> polls the pane until tmux has recorded how the
program ended and returns an Exit. A program that ended at once is still
reported, because the pane is kept after its program ends. C<:timeout-ms> and
C<:cancel> end the wait only; the program keeps running and a later C<wait>
may be called.

=item Wait for the exit status or signal: C<wait>

B<Reading output.> C<capture> returns an Output. Its C<bytes> are the text of
the pane's history and screen as tmux renders it, in UTF-8: one line for each
line the program wrote, each ending in a newline, with the rows of a wrapped
line joined and trailing spaces kept. Escape sequences the program wrote are
not in them, and empty lines below the last written one are left out.

tmux is asked for the screen and C<:max-lines> + 1 rows of history above it.
The newest C<:max-lines> lines of that are kept, 2000 unless you say, and then
the newest C<:max-bytes> bytes, one mebibyte unless you say. A line that wraps
takes several rows, so long lines can leave fewer than C<:max-lines> lines. A
line that starts above the rows read is left out. The byte bound cuts at a
byte, so the output can then start inside a line or inside a UTF-8 sequence.
C<truncated> is True when the pane held lines or bytes older than the ones
returned.

tmux discards history beyond the C<history-limit> option, row by row, before a
capture can see it. C<truncated> does not report those rows, and the first line
returned can be the end of a line whose start was among them.

The end of a program's output can be missing from every capture, and from the
output C<run-program> returns, when the program ends right after writing it:
tmux stops reading a pane once it has collected the program. Before it stops,
tmux looks for output the pane has not read yet, which makes the loss rare; it
was still seen on tmux 3.8. The exit status and signal are exact.

=item Read bounded output: C<capture>

B<Sending input.> C<pane> returns a PaneRef for the program's pane and performs
no I/O. Its C<send-text> and C<send-keys> reach the program.

=item Reach the pane: C<pane>

B<Ending the program.> C<terminate> sends one signal, SIGTERM unless you name
another, and returns False when the program had already ended. It does not
wait; call C<wait> afterwards. A program may ignore the signal. One that closed
its terminal and runs on has not ended.

C<terminate> and C<close> reach the program through a process descriptor, which
needs Linux 5.3 and glibc 2.36 or newer. A program that runs but cannot be
opened is never taken for one that ended: C<terminate> throws an
X::LibTmux::Command of kind C<process> and sends nothing, and C<close> removes
the pane and then throws one of kind C<cleanup>, because it could not watch the
program end.

=item Send a signal: C<terminate>

B<Cleaning up.> C<close> removes the pane the start created, which removes its
window and session unless you added something else to them, and removes nothing
else. Removing the pane hangs the program up; C<close> waits for it to end and
kills one that has not ended after a second. Only the program itself is watched
and killed. A process it started can outlive C<close>: one that ignores the
hangup, even in the same session, and one that left the program's session or
terminal. A second C<close>, or one after the daemon stopped, does nothing. A
handle that is never closed leaves its session in the daemon.

The session a start creates is named C<libtmux-program->, then the process ID
of the caller, a hyphen and eight hexadecimal digits. A start that fails removes
its session, but one that never got tmux's reply to the creation has no handle
to remove it with and can leave the session behind, running C<sleep>. This
lists every such session, and the process ID in a name says whose it was:

=begin code :lang<console>
$ tmux list-sessions -f '#{m:libtmux-program-*,#{session_name}}'
=end code

=item Remove what the start created: C<close>

=head1 How a program is started

tmux runs a pane command of two or more arguments directly, and hands a single
argument to the default shell. Every program is therefore started through
C</bin/sh>, which gets the program and its arguments as positional parameters
and replaces itself with the program, so no shell reads any part of them.

A program that cannot be executed is reported as an exit, the same for a
program of one element and of several: status 127 when it is not found and 126
when it is found but cannot be run. C</bin/sh> prints its message to the pane.

versionadded: 0.0.2
=end pod
