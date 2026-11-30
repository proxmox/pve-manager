package PVE::Report;

use strict;
use warnings;

use PVE::IPRoute2;
use PVE::JSONSchema;
use PVE::LXC::Config;
use PVE::Network::SDN::Dns;
use PVE::Network::SDN::Ipams;
use PVE::QemuServer;
use PVE::Storage;
use PVE::Tools;

my $redaction_placeholder = '<redacted>';

my sub file2text {
    my ($path, $redact) = @_;

    my $content = PVE::Tools::file_get_contents($path);
    $content = $redact->($content, $path) if $redact;
    return "\n# cat $path\n$content\n";
}

# output the content of all the files of a directory
my sub dir2text {
    my ($target_dir, $regexp, $redact) = @_;

    print STDERR "dir2text '${target_dir}${regexp}'...";
    my $text = "# output '${target_dir}${regexp}' file(s)\n";
    PVE::Tools::dir_glob_foreach(
        $target_dir,
        $regexp,
        sub {
            my ($file) = @_;
            return if $file eq '.' || $file eq '..';
            $text .= file2text($target_dir . $file, $redact);
        },
    );
    return $text;
}

my sub redact_qemu_config {
    my ($raw) = @_;

    my $schema = { type => 'object', properties => PVE::QemuServer::json_config_properties({}) };
    return PVE::JSONSchema::redact_raw_config($schema, $raw, $redaction_placeholder);
}

my sub redact_lxc_config {
    my ($raw) = @_;

    my $schema = { type => 'object', properties => PVE::LXC::Config->json_config_properties({}) };
    return PVE::JSONSchema::redact_raw_config($schema, $raw, $redaction_placeholder);
}

my $section_configs = {
    '/etc/pve/sdn/dns.cfg' => 'PVE::Network::SDN::Dns::Plugin',
    '/etc/pve/sdn/ipams.cfg' => 'PVE::Network::SDN::Ipams::Plugin',
    '/etc/pve/storage.cfg' => 'PVE::Storage::Plugin',
};

my sub redact_section_config {
    my ($raw, $path) = @_;

    my $class = $section_configs->{$path} // return $raw;
    return $class->redact_raw_config($raw, $redaction_placeholder);
}

# names like password, db_pass, ADMIN_TOKEN, SECRET_KEY or api_key
my $credential_name_re = qr/
    (?<![a-z0-9])
    (?: (?:[a-z0-9]+_)* (?:password2?|passwd|pass|secret|token) (?:_[a-z0-9]+)* | (?:[a-z0-9]+_)+ key )
/ix;

# credentials in URLs, like in APT sources or proxy settings, in container environment variables
# and in other name=value pairs, like mount options
sub redact_credentials {
    my ($text) = @_;

    $text =~
        s{(?<![a-z0-9+.-])([a-z][a-z0-9+.-]*+://[^\s/:]*):[^\s/]+@}{$1:$redaction_placeholder\@}gi;
    my $env_key_re = qr/(?:lxc\.environment(?:\.\w+)?(?::|\s*=)|env:)/;
    $text =~ s/^($env_key_re\s*$credential_name_re=).+$/$1$redaction_placeholder/gm;
    $text =~ s/($credential_name_re=)(?:,,|[^\s,])+/$1$redaction_placeholder/g;

    return $text;
}

# command -v is the posix equivalent of 'which'
my sub cmd_exists { system("command -v '$_[0]' > /dev/null 2>&1") == 0 }

my $init_report_cmds = sub {
    my $report_def = {
        general => {
            title => 'general system info',
            order => 10,
            cmds => [
                'hostname',
                'date -R',
                'cat /proc/cmdline',
                'pveversion --verbose',
                'cat /etc/hosts',
                'pvesubscription get',
                'cat /etc/apt/sources.list',
                sub { dir2text('/etc/apt/sources.list.d/', '.+\.list') },
                sub { dir2text('/etc/apt/sources.list.d/', '.+\.sources') },
                'apt-cache policy | grep -vP "^ +origin "',
                'apt-mark showhold',
                'pvenode apt history --since ' . (time() - 14 * 24 * 60 * 60),
                'lscpu',
                'pvesh get /cluster/resources --type node --output-format=yaml',
            ],
        },
        'system-load' => {
            title => 'overall system load info',
            order => 20,
            cmds => [
                'top -b -c -w512 -n 1 -o TIME | head -n 30', 'head /proc/pressure/*',
            ],
        },
        storage => {
            order => 30,
            cmds => [
                sub { file2text('/etc/pve/storage.cfg', \&redact_section_config) },
                'pvesm status',
                'cat /etc/fstab',
                'findmnt --ascii',
                'df --human -T',
                'proxmox-boot-tool status',
            ],
        },
        'virtual guests' => {
            order => 40,
            cmds => [
                'qm list',
                sub { dir2text('/etc/pve/qemu-server/', '\d+\.conf', \&redact_qemu_config) },
                'cat /etc/pve/virtual-guest/cpu-models.conf',
                'pct list',
                sub { dir2text('/etc/pve/lxc/', '\d+\.conf', \&redact_lxc_config) },
            ],
        },
        network => {
            order => 45,
            cmds => [
                'ip -details -statistics address',
                'ip -details -4 route show',
                'ip -details -6 route show',
                'cat /etc/network/interfaces',
                sub { dir2text('/etc/network/interfaces.d/', '.*') },
                'cat /etc/pve/sdn/.running-config',
                sub { dir2text('/etc/pve/sdn/', '.+\.cfg', \&redact_section_config) },
                sub { dir2text('/etc/pve/sdn/', '.+\.json') },
            ],
        },
        firewall => {
            order => 50,
            cmds => [
                sub { dir2text('/etc/pve/firewall/', '.+\.fw') },
                'cat /etc/pve/local/host.fw',
                sub { dir2text('/etc/pve/sdn/firewall/', '.+\.fw') },
                'iptables-save -c | column -t -l4 -o" "',
            ],
        },
        cluster => {
            order => 60,
            cmds => [
                'pvecm nodes',
                'pvecm status',
                'cat /etc/pve/corosync.conf 2>/dev/null',
                'ha-manager status',
                'cat /etc/pve/ha/resources.cfg',
                'cat /etc/pve/ha/rules.cfg',
                'cat /etc/pve/datacenter.cfg',
            ],
        },
        jobs => {
            order => 65,
            cmds => [
                'cat /etc/pve/jobs.cfg',
            ],
        },
        replication => {
            order => 67,
            cmds => [
                'cat /etc/pve/replication.cfg',
            ],
        },
        hardware => {
            order => 70,
            cmds => [
                'dmidecode -t bios', 'lspci -nnk',
            ],
        },
        'block devices' => {
            order => 80,
            cmds => [
                'lsblk --ascii -M -o +HOTPLUG,ROTA,PHY-SEC,FSTYPE,MODEL,TRAN,WWN',
                'ls -l /dev/disk/by-*/',
                'iscsiadm -m node',
                'iscsiadm -m session',
            ],
        },
        volumes => {
            order => 90,
            cmds => [
                'pvs', 'lvs', 'vgs',
            ],
        },
    };

    eval {
        my $interfaces = PVE::IPRoute2::ip_link_details();

        for my $iface (sort keys %{$interfaces}) {
            if (PVE::IPRoute2::ip_link_is_physical($interfaces->{$iface})) {
                push @{ $report_def->{network}->{cmds} },
                    "ethtool " . PVE::Tools::shellquote($iface);
            }
        }
    };
    if ($@) {
        print STDERR "building ethtool commands failed: $@";
    }

    if (cmd_exists('zfs')) {
        push @{ $report_def->{volumes}->{cmds} },
            'zpool status',
            'zpool list -v',
            'zfs list',
            'zarcstat',
            ;
    }

    if (-e '/etc/ceph/ceph.conf') {
        push @{ $report_def->{volumes}->{cmds} },
            'pveceph status',
            'ceph osd status',
            'ceph df',
            'ceph osd df tree',
            'ceph device ls',
            'cat /etc/ceph/ceph.conf',
            'ceph config dump',
            'pveceph pool ls',
            'ceph versions',
            'ceph health detail',
            ;
    }

    if (cmd_exists('multipath')) {
        push @{ $report_def->{'block devices'}->{cmds} },
            'cat /etc/pve/multipath.cfg',
            'cat /etc/pve/multipath-overrides.conf',
            'cat /etc/multipath.conf',
            sub { dir2text('/etc/multipath/conf.d/', 'pve-.+\.conf') },
            'cat /etc/multipath/wwids',
            'multipath -ll',
            ;
    }

    if (cmd_exists('nvme')) {
        push @{ $report_def->{'block devices'}->{cmds} }, 'cat /etc/nvme/hostnqn',
            # nodes cloned from one image can share it, which the array cannot tell apart
            'cat /etc/nvme/hostid', 'nvme list-subsys';
    }

    return $report_def;
};

sub generate {
    my $def = $init_report_cmds->();

    my $report = '';
    my $record_output = sub {
        $report .= shift . "\n";
    };

    local $ENV{'PATH'} = '/sbin:/bin:/usr/sbin:/usr/bin';
    my $cmd_timeout = 10; # generous timeout

    my $run_cmd_params = {
        outfunc => $record_output,
        errfunc => $record_output,
        timeout => $cmd_timeout,
        noerr => 1, # avoid checking programs exit code
    };

    my $sorter =
        sub { ($def->{ $_[0] }->{order} // 1 << 30) <=> ($def->{ $_[1] }->{order} // 1 << 30) };

    for my $section (sort { $sorter->($a, $b) } keys %$def) {
        my $s = $def->{$section};
        my $title = $s->{title} // "info about $section";

        $report .= "\n==== $title ====\n";
        for my $command (@{ $s->{cmds} }) {
            eval {
                if (ref $command eq 'CODE') {
                    $report .= PVE::Tools::run_with_timeout($cmd_timeout, $command);
                } else {
                    print STDERR "Process " . $command . "...";
                    $report .= "\n# $command\n";
                    PVE::Tools::run_command($command, %$run_cmd_params);
                }
                print STDERR "OK";
            };
            print STDERR "\n";
            $report .= "\nERROR: $@\n" if $@;
        }
    }

    return redact_credentials($report);
}

1;
