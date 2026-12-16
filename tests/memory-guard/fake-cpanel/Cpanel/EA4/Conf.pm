package Cpanel::EA4::Conf;
# TEST DOUBLE of cPanel's Cpanel::EA4::Conf, only for the memory-guard container
# test. Same public surface used by harden-06 (instance, <attr>([value]), save,
# as_hr, save_from_hr),
# attribute names from
# https://api.docs.cpanel.net/guides/guide-to-perl/guide-to-perl-in-cpanel-apache-configuration/
use strict;
use warnings;
use JSON::PP ();

our $FILE = '/etc/cpanel/ea4/ea4.conf';
my @ATTRS = qw(
  directoryindex extendedstatus fileetag keepalive keepalivetimeout loglevel
  maxrequestworkers maxkeepaliverequests maxconnectionsperchild maxspareservers
  minspareservers rlimit_cpu_hard rlimit_cpu_soft rlimit_mem_hard rlimit_mem_soft
  root_options serverlimit serversignature servertokens startservers threadsperchild timeout traceenable
);
my $instance;

sub instance {
    my ($class) = @_;
    return $instance ||= do {
        my $c = {};
        if ( -e $FILE ) {
            open my $fh, '<', $FILE or die "open $FILE: $!";
            local $/;
            $c = JSON::PP::decode_json(<$fh>);
        }
        bless { c => $c }, $class;
    };
}

for my $attr (@ATTRS) {
    no strict 'refs';
    *{$attr} = sub {
        my $self = shift;
        $self->{c}{$attr} = shift if @_;
        return $self->{c}{$attr};
    };
}

sub as_hr {
    my ($self) = @_;
    return { %{ $self->{c} } };
}

sub save_from_hr {
    my ( $self, $hr ) = @_;
    # test hook: simulate the real API refusing the hash (unverified behaviour)
    die "save_from_hr: refused (test)\n" if -e '/root/k01-fail-save_from_hr';
    $self->{c} = { %{$hr} };
    return $self->save;
}

sub save {
    my ($self) = @_;
    open my $fh, '>', $FILE or die "write $FILE: $!";
    print {$fh} JSON::PP->new->canonical->pretty->encode( $self->{c} );
    close $fh;
    return 1;
}

1;
