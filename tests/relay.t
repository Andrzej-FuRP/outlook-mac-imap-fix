#!/usr/bin/perl
# Run with: perl tests/relay.t
# Starts the relay and a fake IMAP server with a throwaway certificate, all on 127.0.0.1.
use strict;
use warnings;
use Digest::MD5 qw(md5_hex);
use File::Basename qw(dirname);
use File::Spec;
use File::Temp qw(tempdir);
use IO::Socket::INET;
use IO::Socket::SSL;
use Test::More;
use Time::HiRes qw(sleep time);

my $relay = File::Spec->rel2abs(dirname(__FILE__) . '/../outlook_imap_fix.pl');
require $relay;

my $inner = "x {0}\r\ny STARTTLS\n";    # literal content that looks like protocol text
my $sent = "* OK [CAPABILITY IMAP4rev1 STARTTLS IDLE] hi\r\n"
    . "* CAPABILITY IMAP4rev1 STARTTLS\r\n"
    . "* 1 FETCH (UID 96 BODY[TEXT] {0}\r\n)\r\n"
    . "* 2 FETCH (BODY[H] {4}\r\nab\r\n BODY[1] {0}\r\n BODY[2] {" . length($inner) . "}\r\n$inner UID 5)\r\n"
    . "* 3 FETCH (BINARY[1] ~{0}\r\n)\r\n"
    . "A1 OK done\r\n";
my $expected = "* OK [CAPABILITY IMAP4rev1 IDLE] hi\r\n"
    . "* CAPABILITY IMAP4rev1\r\n"
    . "* 1 FETCH (UID 96 BODY[TEXT] \"\")\r\n"
    . "* 2 FETCH (BODY[H] {4}\r\nab\r\n BODY[1] \"\" BODY[2] {" . length($inner) . "}\r\n$inner UID 5)\r\n"
    . "* 3 FETCH (BINARY[1] ~{0}\r\n)\r\n"
    . "A1 OK done\r\n";

# 1. Rewriting, with the stream cut at random places
{
    srand 1;
    my $bad = 0;
    for (1 .. 2000) {
        my ($z, $out, $i) = (Rewriter->new, '', 0);
        while ($i < length $sent) {
            my $k = 1 + int rand((1, 5, 300)[rand 3]);
            $out .= $z->feed(substr $sent, $i, $k);
            $i += $k;
        }
        $bad++ if $out ne $expected || $z->{count} != 2;
    }
    is($bad, 0, 'rewrites {0} only outside literals, however the stream is cut');
}

# 2. Through real sockets and TLS
my $dir = tempdir(CLEANUP => 1);
my $parent = $$;
my @pids;
END { if (defined $parent && $$ == $parent) { my $rc = $?; kill 'TERM', @pids; waitpid $_, 0 for @pids; $? = $rc } }

sub certificate {
    my ($name) = @_;
    open my $fh, '>', "$dir/$name.cnf" or die $!;
    print $fh "[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n[dn]\nCN=$name\n"
        . "[ext]\nsubjectAltName=DNS:$name\nbasicConstraints=critical,CA:TRUE\n";
    close $fh;
    system("/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 2 -config '$dir/$name.cnf'"
        . " -keyout '$dir/$name.key' -out '$dir/$name.crt' 2>/dev/null") == 0 or die 'openssl failed';
    return;
}

my $block = join '', map { chr(($_ * 7919) % 251) } 1 .. 65536;
my $big_size = 40 * 65536;

sub fake_server {
    my ($cert) = @_;
    my $l = IO::Socket::INET->new(LocalAddr => '127.0.0.1', Listen => 64, Proto => 'tcp') or die $!;
    my $port = $l->sockport;
    my $pid = fork;
    die $! if !defined $pid;
    if ($pid) { push @pids, $pid; return $port }
    $SIG{CHLD} = 'IGNORE';
    while (my $c = $l->accept) {
        next if fork;
        IO::Socket::SSL->start_SSL($c, SSL_server => 1,
            SSL_cert_file => "$dir/$cert.crt", SSL_key_file => "$dir/$cert.key") or POSIX::_exit(0);
        while (defined(my $cmd = <$c>)) {
            if ($cmd =~ /^A1 /) { print $c $sent }
            elsif ($cmd =~ /^A2 /) {
                print $c "* 1 FETCH (BODY[] {$big_size}\r\n";
                print $c $block for 1 .. 40;
                print $c ")\r\nA2 OK done\r\n";
            }
            elsif ($cmd =~ /^A3 APPEND \{(\d+)\}/) {
                my ($need, $data) = ($1, '');
                while (length $data < $need) { read($c, $data, $need - length $data, length $data) or last }
                print $c 'A3 OK ' . md5_hex($data) . "\r\n";
            }
            elsif ($cmd =~ /LOGOUT/) { print $c "* BYE\r\n"; last }
        }
        close $c;
        POSIX::_exit(0);
    }
    POSIX::_exit(0);
}

sub start_relay {
    my ($host, $server_port, $log) = @_;
    my $probe = IO::Socket::INET->new(LocalAddr => '127.0.0.1', Listen => 1, Proto => 'tcp') or die $!;
    my $port = $probe->sockport;
    close $probe;
    my $pid = fork;
    die $! if !defined $pid;
    if (!$pid) {
        $ENV{SSL_CERT_FILE} = "$dir/localhost.crt";
        exec '/usr/bin/perl', $relay, '--port', $port, '--server-port', $server_port, '--log', $log, $host;
    }
    push @pids, $pid;
    for (1 .. 100) { return $port if logged($log, qr/listening on/, 1); sleep 0.05 }
    die "the relay did not start\n";
}

sub dial {
    my $s = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $_[0], Proto => 'tcp', Timeout => 5) or die $!;
    return $s;
}

sub slurp { my ($s) = @_; my $d = ''; 1 while sysread $s, $d, 65536, length $d; return $d }

sub logged {
    my ($file, $re, $tries) = @_;
    for (1 .. $tries || 60) {
        if (open my $h, '<', $file) { return 1 if join('', <$h>) =~ $re }
        sleep 0.05;
    }
    return 0;
}

$SIG{PIPE} = 'IGNORE';
$SIG{ALRM} = sub { die "timed out\n" };
alarm 60;
certificate($_) for qw(localhost other.example);
my $good = fake_server('localhost');
my $log = "$dir/good.log";
my $port = start_relay('localhost', $good, $log);

my $s = dial($port);
print $s "A1 UID FETCH 96 (UID BODY.PEEK[TEXT])\r\nA9 LOGOUT\r\n";
is(slurp($s), "$expected* BYE\r\n", 'session through TLS is rewritten and delivered to the end');
ok(logged($log, qr/server closed after \d+s rx=\d+ tx=\d+ rewritten=2/), 'log has counts only');

$s = dial($port);
print $s "A2 FETCH\r\nA9 LOGOUT\r\n";
sleep 0.5;    # a client that reads late must not lose data
is(md5_hex(slurp($s)), md5_hex("* 1 FETCH (BODY[] {$big_size}\r\n" . $block x 40 . ")\r\nA2 OK done\r\n* BYE\r\n"),
    'large download is unchanged');

$s = dial($port);
my $upload = $block x 40;
print $s "A3 APPEND {$big_size}\r\n$upload";
is(scalar <$s>, 'A3 OK ' . md5_hex($upload) . "\r\n", 'large upload is unchanged');
close $s;
ok(logged($log, qr/client closed after/), 'connection ends when Outlook closes it');

my @many = map { dial($port) } 1 .. 20;
print $_ "A1 X\r\n" for @many;
print $_ "A9 LOGOUT\r\n" for @many;
is(scalar(grep { slurp($_) eq "$expected* BYE\r\n" } @many), 20, '20 connections at the same time');

# 3. Certificates that must be refused
my $wrong_name = fake_server('other.example');
my $log2 = "$dir/bad.log";
$s = dial(start_relay('localhost', $wrong_name, $log2));
print $s "A1 LOGIN user secret\r\n";
is(slurp($s), '', 'untrusted certificate: nothing is delivered');
ok(logged($log2, qr/cannot connect to server: .*certificate verify failed/), 'untrusted certificate is refused');

my $log3 = "$dir/name.log";
$s = dial(start_relay('127.0.0.1', $good, $log3));
is(slurp($s), '', 'certificate for another name: nothing is delivered');
ok(logged($log3, qr/cannot connect to server: .*(hostname|name) verification failed/i), 'certificate for another name is refused');

# 4. A name that needs the system resolver: macOS aborts a forked process here unless it was started with exec
my $log4 = "$dir/resolver.log";
$s = dial(start_relay('no-such-host.invalid', 993, $log4));
is(slurp($s), '', 'unknown server: nothing is delivered');
ok(logged($log4, qr/cannot connect to server/), 'unknown server is reported in the log');

done_testing();
