use v6.d;

#| Value-only handle for one program this library started in a session it created.
unit class LibTmux::Program;

use NativeCall;
use LibTmux::Types;
use LibTmux::Exceptions;
use LibTmux::Command :DEFAULT, :internals;
use LibTmux::Engine;
use LibTmux::Transport;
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
    #| Whether the pane held lines or bytes older than the ones in C<bytes>, or tmux had
    #| discarded rows of its history.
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

# Every question to tmux is a process of its own. Many at once are no faster than a few, and
# each would spend its time limit waiting for the others.
my Lock $turns .= new;
my Int $free-turns = 4;
my Promise @waiting;

#| Run one short use of tmux once it is its turn, in the order of the calls. The time limit
#| of a command starts inside, so that it does not count the wait.
sub in-turn(&body) is export(:internals) {
    my $turn = $turns.protect({
        if $free-turns { $free-turns--; Promise } else { @waiting.push(Promise.new); @waiting[*-1] }
    });
    await $turn if $turn.defined;
    my $value;
    my $failure;
    try { $value = body(); CATCH { default { $failure = $_ } } }
    my $next = $turns.protect({ if @waiting { @waiting.shift } else { $free-turns++; Promise } });
    $next.keep(True) if $next.defined;
    $failure.rethrow if $failure.defined;
    $value
}

#| Ask tmux, and ask again when an interrupt stopped the client: one from the terminal goes
#| to the clients of a caller as well. Only for what is safe to repeat.
sub uninterrupted(&ask) is export(:internals) {
    my $reply;
    for ^20 {
        $reply = in-turn(&ask);
        last unless $reply.signal == SIGINT;
    }
    $reply
}

#| Read pane_dead_status and pane_dead_signal; undefined until tmux records either.
sub program-exit(Int $status, Str $signal --> Exit) is export(:internals) {
    return Exit.new(:signal(signal-number($signal))) if $signal.defined;
    return Exit.new(:exitcode($status)) if $status.defined;
    Exit
}

#| Keep the newest lines and bytes of one capture and say whether any were dropped.
#| C<:older> says the pane holds rows above the capture, so its first line may be the end of one.
#| C<:discarded> says tmux dropped rows before the capture.
sub bounded-output(Blob:D $captured, Positive:D $max-lines, Positive:D $max-bytes, Bool:D :$older = False,
                   Bool:D :$discarded = False --> Output:D) is export(:internals) {
    my @lines = $captured.decode('latin1').split("\n");
    # A capture pads the screen with empty lines below the last one written.
    @lines.pop while @lines && !@lines[*-1].chars;
    @lines.shift if $older && @lines;
    my $truncated = $older || $discarded || @lines.elems > $max-lines;
    @lines = @lines.tail($max-lines) if @lines.elems > $max-lines;
    my $bytes = Blob.new((@lines.map(* ~ "\n").join).encode('latin1').list);
    if $bytes.elems > $max-bytes {
        $bytes = $bytes.subbuf($bytes.elems - $max-bytes);
        $truncated = True;
    }
    Output.new(:$bytes, :$truncated)
}

#| Whether tmux may have dropped rows at the history limit. It counts them from 3.8. Before
#| that it does not say, but it drops a tenth of the limit at a time, so a history that is
#| further below the limit is whole. Without a history nothing tells.
sub history-discarded(Count:D $rows, Count:D $limit, Int $counted --> Bool:D) is export(:internals) {
    !$limit || ($counted.defined ?? $counted > 0 !! $rows > $limit - max(1, $limit div 10))
}

#| One line of values to ask tmux for, and to find again in the reply. A user's hook can print
#| something as well and can make the client fail after the command worked, so neither the rest
#| of the reply nor the exit status is the answer. From 3.7 tmux stops a format that takes 100
#| ms and still exits with 0; a line without its end is no answer either. The last format has to
#| be a plain one: then a whole line says that the time had not run out for any before it.
#| A hook can also repeat the line for another pane, so each line says which pane it is about.
my class ReplyLine is export(:internals) {
    has Str:D $!mark = 'LTM1-' ~ (^2 ** 64).pick.base(16);
    has List:D $.formats is required;
    method format(--> Str:D) { ($!mark, |$!formats, 'END').join('/') }
    #| The place and the values of each whole line of a reply.
    method found(Str:D $reply --> List:D) {
        $reply.split("\n").pairs.grep(*.value.starts-with($!mark)).map({
            my @said = .value.split('/');
            .key => @said[1 ..^ *- 1].List if @said.elems == $!formats.elems + 2 && @said[* - 1] eq 'END'
        }).List
    }
    #| Whether tmux stopped in one of the lines.
    method cut(Str:D $reply --> Bool:D) {
        $reply.split("\n").grep(*.starts-with($!mark)).elems != self.found($reply).elems
    }
    #| The values for the one pane that `&ours` knows. Undefined when a line was cut short, when
    #| no line is about that pane, and when two such lines differ.
    method of-one(Str:D $reply, &ours --> List) {
        return List if self.cut($reply);
        my @own = self.found($reply).map(*.value).grep(&ours).unique(:with(&[eqv]));
        @own.elems == 1 ?? @own[0] !! List
    }
}

#| Throw for a command that left no answer, with what tmux said about it.
sub unanswered(Result:D $reply, Str:D $message --> Nil) is export(:internals) {
    my $said = $reply.stderr.decode('utf8-c8').trim;
    X::LibTmux::Decode.new(:schema<program-pane>, :$message).throw unless $reply.exitcode || $reply.signal;
    X::LibTmux::Command.new(:kind<exit>, :outcome(Failed), :stdout($reply.stdout), :stderr($reply.stderr),
        :exitcode($reply.exitcode), :signal($reply.signal), :pid($reply.pid), :reaped($reply.reaped),
        :message($said ?? "$message: $said" !! $message)).throw
}

#| A command that tmux runs together with the next ones: a guard sends all as one list, so
#| nothing else happens in the daemon between them, and a failure ends the list.
my role FollowedBy is export(:internals) {
    has List $.next-commands;
    method source(--> Str:D) { (callsame(), |$!next-commands.map(*.source)).join(' ; ') }
}

#| A command that tmux runs only when a format is true of a pane; the check and the command
#| are one step for the daemon. The list is the pane and the format, and an empty string
#| after them asks for the opposite.
my role OnlyIf is export(:internals) {
    has List $.check;
    method source(--> Str:D) {
        Invocation.new(:argv(['if-shell', '-F', '-t', |$!check])).source ~ ' { ' ~ callsame() ~ ' }'
    }
}

#| A format that is true only when each of `$formats` is. Once its 100 ms are over, tmux reads every
#| further operand as empty, and two empty ones are equal. The last operand is false then.
sub in-time(Str:D $formats --> Str:D) is export(:internals) { '#{&&:' ~ $formats ~ ',1}' }

#| A format that is true while the pane runs the placeholder of a start, whole command for
#| whole command: a hook can quote a part of it.
sub runs-placeholder(Str:D $placeholder --> Str:D) is export(:internals) {
    '#{==:#{pane_start_command},' ~ $placeholder ~ '}'
}

# What a start notes in its pane: the PID of the program, which becomes 0 when the pane is
# respawned or ends a second time, the terminal and the command tmux ran, and the first end.
my constant PROGRAM-OPTION = '@libtmux-program';
my constant COMMAND-OPTION = '@libtmux-program-command';
my constant END-OPTION = '@libtmux-program-ended';
my constant COMMAND = '#{pane_tty} #{pane_start_command}';
my constant PROGRAM-NOTE is export(:internals) = '#{' ~ PROGRAM-OPTION ~ '}';
# Whether a pane still holds what its start put there, for tmux to answer. The command and
# the PID tell. From 3.8 tmux names no process once a program has ended or closed its
# terminal. The 0 then tells a second run of the same command; so does its terminal when it
# replaced a running program in a hook, unless the system gave it the same one. From 3.8a a
# pane that was emptied has no terminal name.
# Until the start has noted a PID, the pane is the start's only while its placeholder runs.
# tmux takes time for every character at every depth, so this is kept short and flat.
sub holds(Str $placeholder --> Str:D) is export(:internals) {
    my $program = '#{==:NOTED #{' ~ COMMAND-OPTION ~ '},#{?#{pane_pid},#{pane_pid},#{?NOTED,NOTED,-}} ' ~ COMMAND ~ '}';
    my $held = $placeholder.defined
        ?? '#{||:' ~ $program ~ ',#{==:NOTED#{pane_start_command},' ~ $placeholder ~ '}}' !! $program;
    in-time('#{!=:#{pane_tty},},' ~ $held).subst('NOTED', PROGRAM-NOTE, :g)
}

# How long a wait without a time limit goes on for a pipe once the program has ended.
my constant PIPE-SECONDS = 30;

# What tmux says of a pane that holds the program.
my class PaneState {
    has Bool:D $.dead is required;
    has Int $.status;
    has Str $.signal;
    has Int $.pid;
    has Int:D $.rows is required;
    has Bool:D $.discarded is required;
    # Whether a pipe is open on the pane. This library opens none there, so it is a user's.
    has Bool:D $.piped is required;
    #| What the command before the question printed.
    has Blob:D $.printed is required;
    # Whether tmux has collected the program. Until it has, no other process can get its PID.
    method collected(--> Bool:D) { $!status.defined || $!signal.defined }
}

#| Commands that tie a pane to the program running in it; a start sends them in one list with
#| its respawn, so the pane-created hook cannot run for that one. It is new in 3.8, and older
#| releases always name the process. tmux runs no such hook for a respawn inside another
#| hook, so the pane-died hook notes a second end. Both keep a global one off the pane.
#| tmux can stop a note like any other format, so notes that do not fit the pane are made twice.
#| A hook can keep tmux waiting in between until the program has ended, and from 3.8 tmux then
#| names no process; the PID that was noted stays.
sub hold-program(PaneId:D $pane --> List:D) is export(:internals) {
    my &option = -> *@rest { Invocation.new(:argv(['set-option', '-p', |@rest])) };
    my $pid = '#{?#{pane_pid},#{pane_pid},' ~ PROGRAM-NOTE ~ '}';
    my &notes = {
        option('-F', '-t', $pane, PROGRAM-OPTION, $pid)
            but FollowedBy((option('-F', '-t', $pane, COMMAND-OPTION, COMMAND),))
    };
    my $noted = in-time('#{==:' ~ PROGRAM-NOTE ~ '#{' ~ COMMAND-OPTION ~ '},' ~ $pid ~ COMMAND ~ '}');
    (notes(), notes() but OnlyIf(($pane, $noted, '')),
     option('-q', '-t', $pane, 'pane-created', option('-t', $pane, PROGRAM-OPTION, '0').source),
     option('-t', $pane, 'pane-died', (
         option('-t', $pane, PROGRAM-OPTION, '0') but OnlyIf(($pane, in-time('#{' ~ END-OPTION ~ '}'))),
         option('-t', $pane, END-OPTION, '1')).map(*.source).join(' ; '))).List
}

#| Captured connection settings; retaining them owns no process.
has Endpoint:D $.endpoint is required;
#| Captured daemon identity used to reject the handle after a replacement.
has Incarnation:D $.incarnation is required;
#| Session the start created; C<close> removes it unless something else was added to it.
has SessionId:D $.session-id is required;
#| Pane the start created, which holds the program.
has PaneId:D $.pane-id is required;
#| Time limit of each tmux command in milliseconds; a start passes that of its Server.
has Positive:D $.timeout-ms = 10_000;
#| Process ID of the program, as tmux gave it when it started the program.
has Positive $.pid;
# What the pane ran before the program. Without it, a pane that no start has noted is refused.
has Str $!placeholder is built;

method !gate(Str:D $method --> Nil) {
    # The class that declares the method is the one the registry names, also in a subclass.
    require-api(operation-capabilities($!incarnation), ::?CLASS.^name ~ '.' ~ $method);
}

method !with-runtime(&body) {
    my $runtime = Runtime.new(:endpoint($!endpoint), :$!timeout-ms);
    my $value;
    my $failure;
    try { $value = body($runtime); CATCH { default { $failure = $_ } } }
    # Closing awaits. In a LEAVE or a CATCH of a pool thread that can run the rest twice.
    $runtime.close;
    $failure.rethrow if $failure.defined;
    $value
}

# FORMAT that is true for the program's pane.
method !mine(--> Str:D) { '#{==:#{pane_id},' ~ $!pane-id ~ '}' }

# FORMAT that is true while the pane holds the program. A started program has its note.
method !holds(--> Str:D) { holds($!pid.defined ?? Str !! $!placeholder) }

# What tmux says of the pane, after `$first` when one is given, or Nil once the pane no
# longer exists. A pane that was respawned is refused.
method !state(Runtime:D $runtime, Invocation :$first = Invocation, Cancellation :$cancel = Cancellation) {
    my $line = ReplyLine.new(:formats((self!holds, |<pane_dead pane_dead_status pane_dead_signal
        pane_pid history_size history_limit history_collected alternate_on pane_pipe pane_id>.map({ '#{' ~ $_ ~ '}' })).List));
    my $question = Invocation.new(:argv(['list-panes', '-t', $!pane-id, '-f', self!mine, '-F', $line.format]));
    my $command = $first.defined ?? ($first but FollowedBy(($question,))) !! $question;
    my $respawned = X::LibTmux::StaleReference.new(
        :message('The pane of this program was respawned and holds another one'));
    my $reply;
    my $lost = False;
    # An answer that tmux cut short is asked for again.
    for ^3 {
        $reply = uninterrupted({ $runtime.execute($command, :incarnation($!incarnation), :$cancel, :!check) });
        my $text = $reply.stdout.decode('latin1');
        with $line.found($text).first(*.value.tail eq $!pane-id) -> $found {
            my ($holds, $dead, $status, $signal, $pid, $rows, $limit, $counted, $alternate, $piped)
                = $found.value.list;
            $respawned.throw unless $holds eq '1';
            # tmux can empty a pane without a trace in it. It then reports neither the end of
            # the program nor its process, and the process is gone. One that has only just ended
            # looks the same once, so this is asked again.
            $lost = $!pid.defined && !$status && !$signal && !$pid && !self!started-by-tmux($!pid);
            next if $lost;
            my $exit = program-exit($status ?? $status.Int !! Int, $signal || Str);
            # Emptied under a running program, a pane of 3.8 reads as one whose program ended by
            # that hangup, or as one whose program closed its terminal and runs on. tmux takes
            # text only for an empty pane, and here gets none.
            $respawned.throw if !$pid && (!$exit.defined || $exit.signal ~~ SIGHUP.Int)
                && uninterrupted({ $runtime.execute(Invocation.new(:argv(['display-message', '-I',
                    '-t', $!pane-id])), :incarnation($!incarnation), :$cancel, :!check) }).outcome == Complete;
            return PaneState.new(:dead($dead eq '1'), :status($status ?? $status.Int !! Int),
                :signal($signal || Str), :pid($pid ?? $pid.Int !! Int), :rows($rows.Int),
                :piped($piped eq '1'),
                # The alternate screen hides the rows of the main one. A child that writes on, or
                # a pipe, can keep tmux from reading the rest of an ended program's output.
                :discarded($alternate eq '1' || ($exit.defined && $dead ne '1')
                    || history-discarded($rows.Int, $limit.Int, $counted ?? $counted.Int !! Int)),
                :printed($text.split("\n").head($found.key).map(* ~ "\n").join.encode('latin1')));
        }
        return Nil if $reply.stderr.decode('utf8-c8').contains("can't find pane");
    }
    $respawned.throw if $lost;
    unanswered($reply, 'tmux did not say what the pane of this program holds')
}

# The same for a pane that has to exist.
method !present(Runtime:D $runtime, *%options --> PaneState:D) {
    self!state($runtime, |%options) // X::LibTmux::Cardinality.new(:entity<pane>, :count(0),
        :message('The pane of this program no longer exists')).throw
}

# Whether tmux started the process and has not collected it; after that its PID can go to
# another process.
method !started-by-tmux(Int:D $pid --> Bool:D) {
    my $stat = try "/proc/$pid/stat".IO.slurp;
    so $stat && $stat.substr($stat.rindex(')') + 1).words[1] eq $!incarnation.pid.Str
}

# A descriptor for the running program, or -1 when it has already exited.
method !pidfd(Runtime:D $runtime, PaneState:D $state --> Int:D) {
    return -1 if $state.collected;
    my $pid = $!pid // $state.pid;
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
        # What is true of the process now was true when the descriptor was opened. That tmux
        # still has it is part of the answer.
        my $running = False;
        LEAVE native-close($fd) unless $running;
        my $after = self!present($runtime);
        $running = !$after.collected && ($after.pid // $pid) == $pid;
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
        my $until = $deadline;
        # The latest time to wait for a pipe, and the last time one was seen.
        my $drained;
        my $piped;
        my $delay = 0.01;
        loop {
            X::LibTmux::Command.new(:kind<cancelled>, :outcome(NotStarted),
                :message('The wait was cancelled; the program was left running')).throw
                if !$exit.defined && $cancel.defined && $cancel.cancelled;
            my $state = self!present($runtime, |(:$cancel unless $exit.defined));
            # tmux can know how the program ended before it has read the rest of the output;
            # it marks the pane dead after both. A child that holds the terminal keeps it from
            # the second, so the rest gets one second. A pipe with output left does so too, and
            # what it has not written is lost with the pane, so the second starts after the pipe.
            with program-exit($state.status, $state.signal) {
                $drained //= $deadline // now + PIPE-SECONDS;
                $piped = now if !$exit.defined
                    || ($state.piped && !($cancel.defined && $cancel.cancelled));
                $until = min($piped + 1, $drained);
                $exit = $_;
                last if $state.dead;
            }
            my $left = $until.defined ?? $until - now !! Inf;
            unless $left > 0 {
                last if $exit.defined;
                X::LibTmux::Command.new(:kind<timeout>, :outcome(NotStarted),
                    :message('The program had not ended at the wait deadline; it was left running')).throw;
            }
            my $pause = Promise.in(min($delay, $left));
            await $cancel.defined && !$exit.defined ?? Promise.anyof($pause, $cancel.when-cancelled) !! $pause;
            $delay = min($delay * 2, 0.1);
        }
        $exit
    })
}

#| Read the newest lines the pane holds; empty lines below the last written one are left out.
method capture(Positive:D :$max-lines = 2000,
               Positive:D :$max-bytes = 1024 * 1024 --> Output:D) is single-operation {
    self!gate('capture');
    self!with-runtime(-> $runtime {
        # One row more than the bound. tmux reads a start below -2**31 as no history at all.
        my $rows = min($max-lines + 1, 2 ** 31);
        my $state = self!present($runtime, :first(Invocation.new(:argv([
            'capture-pane', '-p', '-J', '-t', $!pane-id, '-S', (-$rows).Str]))));
        # Rows above the capture may hold the start of its first line.
        bounded-output($state.printed, $max-lines, $max-bytes,
            :older($state.rows > $rows), :discarded($state.discarded))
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
        my $state = self!state($runtime);
        if $state.defined {
            my $fd = -1;
            my $unwatched;
            # A running program that cannot be opened still loses its pane.
            {
                $fd = self!pidfd($runtime, $state);
                CATCH {
                    # Its daemon was replaced, its pane was respawned, or the pane is gone.
                    when X::LibTmux::StaleReference | X::LibTmux::Cardinality { .rethrow }
                    default { $unwatched = $_ }
                }
            }
            LEAVE native-close($fd) if $fd >= 0;
            # tmux checks and removes in one step, so a pane respawned until then stays. It can
            # stop the check as well, and then nothing is removed.
            my $removal = Invocation.new(:argv(['kill-pane', '-t', $!pane-id]))
                but OnlyIf(($!pane-id, self!holds));
            my $there = True;
            for ^3 {
                uninterrupted({ $runtime.execute($removal, :incarnation($!incarnation), :!check) });
                last unless $there = self!state($runtime).defined;
            }
            X::LibTmux::Command.new(:kind<cleanup>, :outcome(Failed),
                :message('The pane of this program could not be removed')).throw if $there;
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
                        :pid($!pid // $state.pid // Int),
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
A method that talks to tmux opens a short-lived client and closes it, under the
C<:timeout-ms> of the Server that started the program. At most four of these
uses of tmux run at once in one process and the others wait their turn, so with
many programs at once a deadline or a cancellation can take effect late.

C<pid> is the program's process ID. Once something else has respawned the pane,
with another program, with the same one or with none, C<wait>, C<capture> and
C<terminate> throw an X::LibTmux::StaleReference, and C<close> leaves the pane
and what it holds alone. That also holds after the new program has ended.

To tell, a start notes the PID, the terminal and the command in options of its
pane whose names start with C<@libtmux-program>, and tmux compares them. From
3.8 tmux names no process once a program has ended. Hooks of the pane's own
then note a second run of the same command: C<pane-created> when it starts, and
C<pane-died> when the pane sees a second end. tmux runs neither, or only late,
while a hook runs. One case is left there. When a hook respawns the pane with
the same command, or a client does so while a hook keeps tmux waiting, that run
can be taken for the program's once it has ended: if it came after the
program's end and the hook still ran, or if it replaced the running program and
got the same terminal.

A pane that C<respawn-pane -E> emptied is refused too. From 3.8a it has no
terminal name. On 3.8 tmux names no process for it, and then says whether the
pane is empty.
A program that ignored the hangup when its pane was respawned or emptied runs
on, and C<close> does not end it once the pane is refused.

Its session gets an empty C<after-capture-pane> hook, so that no global one
prints into the output. Global hooks of these three names do not run for the
program.

B<The tmux it needs.> The program run needs tmux 3.7 or newer. On an older
daemon the Server methods create nothing, and C<wait>, C<capture>,
C<terminate> and C<close> send no command; each throws X::LibTmux::Unsupported.

B<Waiting for the end.> C<wait> polls the pane until tmux has recorded how the
program ended and returns an Exit. A program that ended at once is still
reported, because the pane is kept after its program ends. C<:timeout-ms> and
C<:cancel> end the wait only; the program keeps running and a later C<wait>
may be called. A child that the program left on the terminal does not hold the
wait up: tmux then has one second to read the rest of the output.

Someone can pipe the pane to a command of their own, with C<pipe-pane> or a hook
that runs it. What the command has not taken is lost when the pane is removed.
So while a pipe is open and tmux has not marked the pane dead, the wait goes on
until C<:timeout-ms>, or for 30 seconds without one, and then still returns the
Exit. C<close> does not wait for a pipe, nor does a run that met its deadline or
was cancelled.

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
capture can see it. C<truncated> is True then as well, and the first line
returned can be the end of a line whose start was among those rows. tmux 3.7
does not say whether it discarded any. There C<truncated> is also True when more
than nine tenths of the history are in use, and it can miss rows when someone
resized the pane. On every release it is True for a pane without a history, and
while the pane shows the alternate screen, which hides the last rows of the
main one, or while a child or a pipe keeps the pane of an ended program open.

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
window and session unless something else was added to them, for instance by an
C<after-new-session> hook that splits the window, and removes nothing else.
Removing the pane hangs the program up; C<close> waits for it to end and
kills one that has not ended after a second. Only the program itself is watched
and killed. A process it started can outlive C<close>: one that ignores the
hangup, even in the same session, and one that left the program's session or
terminal. A second C<close>, or one after the daemon stopped, does nothing. A
handle that is never closed leaves its session in the daemon, and so does a
caller that an interrupt ends. One that catches C<SIGINT> and fires the
C<:cancel> of its run has the session removed, also when more interrupts come.

The session a start creates is named C<libtmux-program->, then the process ID
of the caller, a hyphen and eight hexadecimal digits. A start that fails or is
cancelled finds its pane by that name and removes it. A pane is changed or
removed only while tmux finds the command of this start in it, so a wrong or
unfinished answer changes no other pane. When the start cannot tell that its
own pane is gone, it throws C<X::LibTmux::Command> of kind C<cleanup>, which
names the session that may stay behind. This lists every such session, and the
process ID in a name says whose it was:

=begin code :lang<console>
$ tmux list-sessions -f '#{m:libtmux-program-*,#{session_name}}'
=end code

=item Remove what the start created: C<close>

=head1 How a program is started

tmux runs a pane command of two or more arguments directly, and hands a single
argument to the default shell. Every program is therefore started through
C</usr/bin/env>, which replaces itself with the program. No shell reads any
part of it, and every variable of C<:environment> and of tmux reaches the
program as it is, also one whose name a shell cannot use. A program whose name
contains C<=> or is a lone C<-> is started through C<nice> from C<PATH> too,
because C<env> would not take such a name for a program.

Arguments, directory and environment travel in one tmux command, which has to
fit in the C<max-command-bytes> of the Server. By default that leaves room for
about 9 KB of plain text, and for less when it has many quotes. A longer one
is refused with C<X::LibTmux::Command>.

A program that cannot be executed is reported as an exit, the same for a
program of one element and of several: status 127 when it is not found and 126
when it is found but cannot be run. C<env> prints its message to the pane.

versionadded: 0.0.2
=end pod
