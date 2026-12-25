#!/usr/bin/perl
# Loopback IMAP relay that works around a sync hang in Outlook for Mac.
#
# Outlook stops reading when a server sends an empty body part as a zero-length
# literal ({0}). This relay rewrites it as "" (same meaning in IMAP) and removes
# STARTTLS from capability lists, because the loopback leg is not encrypted.
# Everything else passes through unchanged.
#
# Outlook -> 127.0.0.1:1993 (this Mac only) -> TLS, verified -> your IMAP server
# The log holds only connection times, byte counts and rewrite counts.
#
# Needs only the Perl that comes with macOS.
use strict;
use warnings;

package Rewriter;    # server-to-client filter; never touches bytes inside a literal

use constant MAXLINE => 32 * 1024 * 1024;

sub new { return bless { buf => '', need => 0, count => 0 }, shift }

sub feed {
    my ($self, $data) = @_;
    my ($out, $pos, $end) = ('', 0, length $data);
    while ($pos < $end) {
        if ($self->{need}) {
            my $k = $self->{need} < $end - $pos ? $self->{need} : $end - $pos;
            $out .= substr $data, $pos, $k;
            $self->{need} -= $k;
            $pos += $k;
            next;
        }
        my $i = index $data, "\n", $pos;
        if ($i < 0) {
            $self->{buf} .= substr $data, $pos;
            die "protocol line too long\n" if length $self->{buf} > MAXLINE;
            last;
        }
        my $line = $self->{buf} . substr $data, $pos, $i + 1 - $pos;
        $self->{buf} = '';
        $pos = $i + 1;
        if ($line =~ /(~?)\{([0-9]+)\+?\}\r?\n\z/) {
            if ($2 == 0 && $1 eq '') {
                $self->{buf} = substr($line, 0, $-[0]) . '""';
                $self->{count}++;
                next;
            }
            $self->{need} = $2;
        }
        $line =~ s/ STARTTLS//g
            if $line =~ /\A\* CAPABILITY / || index(substr($line, 0, 64), '[CAPABILITY ') >= 0;
        $out .= $line;
    }
    return $out;
}

package main;

use Errno qw(EAGAIN EINTR EWOULDBLOCK);
use Getopt::Long;
use IO::Socket::INET;
use IO::Socket::SSL;
use POSIX ();
use Socket qw(IPPROTO_TCP SO_KEEPALIVE SOL_SOCKET);

use constant BUFFER => 256 * 1024;

my $logfile;

sub logline {
    my $line = POSIX::strftime('%Y-%m-%d %H:%M:%S ', localtime) . join('', @_) . "\n";
    if (defined $logfile && open my $fh, '>>', $logfile) {
        syswrite $fh, $line;
        close $fh;
    } else {
        syswrite STDERR, $line;
    }
    return;
}

sub again { return $! == EAGAIN || $! == EWOULDBLOCK || $! == EINTR }
sub tls_again { return $SSL_ERROR && ($SSL_ERROR == SSL_WANT_READ || $SSL_ERROR == SSL_WANT_WRITE) }

# Copies data both ways until one side closes, then delivers what is still buffered.
sub relay {
    my ($client, $server, $fix, $stat) = @_;
    my ($to_client, $to_server, $why, $deadline) = ('', '', '', 0);
    my ($read_wants_write, $write_wants_read) = (0, 0);    # TLS may need the opposite direction
    $_->blocking(0) for $client, $server;
    while (1) {
        if ($why) {
            last if !length($why =~ /^server/ ? $to_client : $to_server) || time > $deadline;
        }
        my $from_server = !$why && length $to_client < BUFFER;
        my $from_client = !$why && length $to_server < BUFFER;
        my ($r, $w) = ('', '');
        vec($r, fileno $client, 1) = 1 if $from_client;
        vec($r, fileno $server, 1) = 1 if $from_server || $write_wants_read;
        vec($w, fileno $client, 1) = 1 if length $to_client;
        vec($w, fileno $server, 1) = 1 if $read_wants_write || (length $to_server && !$write_wants_read);
        my $n = select $r, $w, undef, $from_server && $server->pending ? 0 : $why ? 5 : undef;
        die "select: $!\n" if $n < 0 && !again();

        if ($from_server) {
            $n = $server->sysread(my $data, 65536);
            $read_wants_write = !defined $n && tls_again() && $SSL_ERROR == SSL_WANT_WRITE;
            if ($n) {
                $stat->{rx} += $n;
                $to_client .= $fix->feed($data);
            } elsif (defined $n || !tls_again()) {
                $why = defined $n ? 'server closed' : 'server closed (' . ($SSL_ERROR || $!) . ')';
            }
        }
        if ($from_client && !$why) {
            $n = sysread $client, my $data, 65536;
            if ($n) {
                $stat->{tx} += $n;
                $to_server .= $data;
            } elsif (defined $n || !again()) {
                $why = defined $n ? 'client closed' : "client closed ($!)";
            }
        }
        $deadline ||= time + 10 if $why;
        if (length $to_client) {
            $n = syswrite $client, $to_client;
            if ($n) { substr $to_client, 0, $n, '' }
            elsif (!again()) { $why = "client closed ($!)"; last }
        }
        if (length $to_server) {
            $n = $server->syswrite($to_server, 16384);
            $write_wants_read = !defined $n && tls_again() && $SSL_ERROR == SSL_WANT_READ;
            if ($n) { substr $to_server, 0, $n, '' }
            elsif (!tls_again()) { $why = 'server closed (' . ($SSL_ERROR || $!) . ')'; last }
        }
    }
    return $why;
}

sub handle {
    my ($client, $host, $port) = @_;
    my ($start, $stat, $fix) = (time, { rx => 0, tx => 0 }, Rewriter->new);
    my $server = IO::Socket::SSL->new(
        PeerHost            => $host,
        PeerPort            => $port,
        Timeout             => 20,
        SSL_version         => 'SSLv23:!SSLv2:!SSLv3:!TLSv1:!TLSv1_1',
        SSL_verify_mode     => SSL_VERIFY_PEER,
        SSL_hostname        => $host,
        SSL_verifycn_name   => $host,
        SSL_verifycn_scheme => 'imap',
    );
    my $why;
    if ($server) {
        setsockopt $server, SOL_SOCKET, SO_KEEPALIVE, 1;
        # macOS: TCP_KEEPALIVE, TCP_KEEPINTVL, TCP_KEEPCNT
        setsockopt $server, IPPROTO_TCP, $_->[0], $_->[1] for [0x10, 60], [0x101, 15], [0x102, 4];
        $why = eval { relay($client, $server, $fix, $stat) } || "error: $@";
    } else {
        $why = 'cannot connect to server: ' . ($SSL_ERROR || $!);
    }
    $why =~ s/\s+/ /g;
    logline(sprintf '%s after %ds rx=%d tx=%d rewritten=%d', $why, time - $start, @$stat{qw(rx tx)}, $fix->{count});
    return;
}

sub main {
    my ($port, $server_port, $connection) = (1993, 993);
    my $ok = GetOptions('port=i' => \$port, 'server-port=i' => \$server_port, 'log=s' => \$logfile,
        'connection' => \$connection);    # internal: serve the one connection on standard input
    die "Usage: $0 [--port 1993] [--server-port 993] [--log FILE] imap.example.com\n" if !$ok || @ARGV != 1;
    my $host = $ARGV[0];
    umask 077;
    $SIG{PIPE} = 'IGNORE';
    if ($connection) {
        handle(IO::Socket::INET->new_from_fd(0, '+<'), $host, $server_port);
        POSIX::_exit(0);
    }
    $SIG{CHLD} = 'IGNORE';
    my $listener = IO::Socket::INET->new(
        LocalAddr => '127.0.0.1', LocalPort => $port, Proto => 'tcp', Listen => 64, ReuseAddr => 1);
    if (!$listener) {
        logline("cannot listen on port $port: $!");
        exit 1;
    }
    logline("listening on 127.0.0.1:$port for $host:$server_port");
    while (1) {
        my $client = $listener->accept;
        if (!$client) {
            select undef, undef, undef, 0.2;
            next;
        }
        rename $logfile, "$logfile.1" if defined $logfile && (-s $logfile || 0) > 500_000;
        my $pid = fork;
        if (!defined $pid) {
            logline("cannot start a connection: $!");
            sleep 1;
        } elsif (!$pid) {
            # A fresh process, because macOS aborts forked ones that use its network libraries.
            open STDIN, '<&', $client or POSIX::_exit(1);
            exec $^X, $0, '--connection', '--server-port', $server_port,
                (defined $logfile ? ('--log', $logfile) : ()), $host or POSIX::_exit(1);
        }
        close $client;
    }
    return;
}

main() unless caller;
1;
