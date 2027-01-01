use v6.d;
use LibTmux;

sub MAIN(Str:D :$tmux = 'tmux') {
    my $server = Server.start(:binary($tmux), :name<work>,
        :shell-command('exec cat'));
    LEAVE $server.close if $server.defined;

    unless $server.capabilities.supports('program-owned') {
        say 'This tmux is older than the program run needs';
        return;
    }
    # tmux can lose what a program writes just before it ends, so it waits.
    my $script = 'printf "%s\n" "$@"; sleep 1; exit 3';
    my $run = $server.run-program(
        ['/bin/sh', '-c', $script, 'sh', 'two words', '$HOME; *'],
        :timeout-ms(30_000));
    print $run.output.bytes.decode('utf8');
    say 'truncated: ' ~ $run.output.truncated;
    say 'exit status: ' ~ $run.exit.exitcode;
}
