package Koha::Plugin::Com::ByWaterSolutions::PatronsImporterAdvanced;

## It's good practice to use Modern::Perl
use Modern::Perl;

## Required for all plugins
use base qw(Koha::Plugins::Base);

use C4::Context;
use C4::Log qw(logaction);
use Koha::Config;
use Koha::Database;
use Koha::Email;
use Koha::Encryption;
use Koha::File::Transport;
use Koha::File::Transports;
use Koha::Libraries;
use Koha::Patron::Attribute::Types;
use Koha::Patron::Categories;
use Koha::Patrons::Import;
use Koha::Patron::Attributes;
use Koha::Patron::Image;
use Koha::Patron::Images;
use Koha::TemplateUtils qw(process_tt);

use Koha::Plugin::Com::ByWaterSolutions::PatronsImporterAdvanced::YamlLines
  qw(outline line_for_path duplicate_keys pointer_segment pointer_segments);
use GD;
use Archive::Zip qw( :ERROR_CODES );
use Cwd          qw( realpath );
use File::Spec;

use Data::Dumper;
use Encode;
use File::Temp qw(tempdir tempfile);
use JSON::Validator;
use Text::CSV;
use Storable qw(dclone);
use Text::CSV::Slurp;
use Try::Tiny;
use XML::Simple;
use XML::Simple qw( XMLin );
use YAML::XS qw(Load Dump);

use Digest::SHA qw(sha256_hex);
use JSON         qw(encode_json decode_json);
use POSIX        qw(strftime);

## Here we set our plugin version
our $VERSION         = "{VERSION}";
our $MINIMUM_VERSION = "{MINIMUM_VERSION}";

our $metadata = {
    name            => 'Advanced Patrons Importer',
    author          => 'Kyle M Hall',
    date_authored   => '2024-06-12',
    date_updated    => "1900-01-01",
    minimum_version => $MINIMUM_VERSION,
    maximum_version => undef,
    version         => $VERSION,
    description     =>
'Automate importing patron CSV files with column mapping and transformations',
};

# Limits for _import_photo/_import_photo_batch, matching Koha core Bug
# 43637's Koha::Patron::Image::Import (see the Phase 2 spec's "Forward
# compatibility" section) so a future swap to that class needs no data
# changes.
use constant PHOTO_MAX_FILE_SIZE      => 2_097_152;    # 2MB
use constant PHOTO_MAX_WIDTH          => 200;
use constant PHOTO_MAX_HEIGHT         => 300;
use constant PHOTO_IMAGE_EXTENSION_RE => qr/\.(?:jpe?g|png|gif|xpm)$/i;
use constant PHOTO_MAX_ZIP_MEMBERS    => 1000;

=head3 new

=cut

sub new {
    my ( $class, $args ) = @_;

    ## We need to add our metadata here so our base class can access it
    $args->{'metadata'} = $metadata;
    $args->{'metadata'}->{'class'} = $class;

    ## Here, we call the 'new' method for our base class
    ## This runs some additional magic and checking
    ## and returns our actual $self
    my $self = $class->SUPER::new($args);

    return $self;
}

=head3 configure

=cut

sub configure {
    my ( $self, $args ) = @_;
    my $cgi = $self->{'cgi'};

    unless ( $cgi->param('save') ) {
        my $template = $self->get_template( { file => 'configure.tt' } );

        if ( $cgi->param('sync') ) {
            $self->cronjob_nightly( { send_sync_report => 1 } );
            $template->param( sync_report_ran => 1, );
        }

        if ( $cgi->param('migrate') ) {
            try {
                $template->param(
                    migration           => $self->migrate_sftp_to_file_transports(),
                    migration_completed => 1,
                );
            }
            catch {
                $template->param( migration_error => "$_" );
            };
        }

        try {
            ## Grab the values we already have for our settings, if any exist
            $template->param(
                configuration => Koha::Encryption->new->decrypt_hex(
                    $self->retrieve_data('configuration')
                )
            );
        };

        if ( $cgi->param('test') ) {
            my $data = $self->get_configuration();

            my @results;
            foreach my $job (@$data) {
                unless ( $job->{file_transport_id} ) {
                    push(
                        @results,
                        {
                            job   => $job,
                            ok    => 0,
                            error => 'Job has no file_transport_id configured - it will be skipped by the importer',
                        }
                    );
                    next;
                }
                my $result = $self->_test_job_transport($job);
                push( @results, { job => $job, %$result } );
            }

            $template->param( results => \@results, test_completed => 1 );
        }

        $self->output_html( $template->output() );
    }
    else {
        my $configuration = scalar $cgi->param('configuration');
        my $result        = $self->validate_configuration($configuration);

        if ( @{ $result->{errors} } && !$cgi->param('save_anyway') ) {
            my $template = $self->get_template( { file => 'configure.tt' } );
            $template->param(
                configuration        => $configuration,
                validation_errors    => $result->{errors},
                valid_output_columns => $result->{valid_columns},
            );
            $self->output_html( $template->output() );
        }
        else {
            $self->save_configuration($configuration);
            $self->go_home();
        }
    }
}

=head3 save_configuration

Stores the given configuration YAML, encrypted, and logs the change with passwords redacted.

=cut

sub save_configuration {
    my ( $self, $configuration ) = @_;

    # Log previous configuration, redact sftp passwords
    my $current_configuration = eval { $self->get_configuration() };
    my $current_yaml          = _redacted_yaml($current_configuration);
    my $new_configuration     = eval {
        YAML::XS::Load( Encode::encode_utf8($configuration) );
    };
    my $new_yaml = _redacted_yaml($new_configuration);
    logaction("PatronsImporterAdvanced", "ChangeConfiguration", "", $new_yaml, "", $current_yaml);

    my $encrypted = Koha::Encryption->new->encrypt_hex($configuration);

    $self->store_data( { configuration => $encrypted } );

    C4::Log::logaction( 'SYSTEMPREFERENCE', 'MODIFY', undef,
        "PatronsImporterAdvanced: $encrypted" );
}

sub _redacted_yaml {
    my ($configuration) = @_;

    return "" unless $configuration;

    my $redacted = dclone($configuration);
    $redacted = [$redacted] unless ref $redacted eq 'ARRAY';
    foreach my $job (@$redacted) {
        $job->{sftp}->{password} = "*****" if ref $job eq 'HASH' && $job->{sftp};
    }

    return YAML::XS::Dump($redacted);
}

=head3 _migrate_job_transport

Given a single job hashref, if it has a legacy C<sftp>, C<local>, or
C<file_transport> block and no C<file_transport_id> yet, point the job at
the equivalent C<file_transport_id> and remove the legacy block. C<sftp>/
C<local> blocks get a brand new C<Koha::File::Transport> row created for
them; a C<file_transport> block already references an existing one (by id
or by name), so it's simply resolved and pointed to directly. Idempotent: a
job that already has C<file_transport_id>, or has none of the three legacy
blocks, is returned unchanged.

=cut

sub _migrate_job_transport {
    my ( $self, $job ) = @_;

    return $job if $job->{file_transport_id};

    if ( my $ft = $job->{file_transport} ) {
        my $transport;
        if ( $ft->{id} ) {
            $transport = Koha::File::Transports->find( $ft->{id} );
            die "Patrons Importer - MIGRATION ERROR: No file transport found with id $ft->{id}"
              unless $transport;
        }
        elsif ( $ft->{name} ) {
            my $transports = Koha::File::Transports->search( { name => $ft->{name} } );
            my $count       = $transports->count;
            die "Patrons Importer - MIGRATION ERROR: No file transport found named '$ft->{name}'"
              unless $count;
            die "Patrons Importer - MIGRATION ERROR: $count file transports are named '$ft->{name}', use id instead"
              if $count > 1;
            $transport = $transports->next;
        }
        else {
            die "Patrons Importer - MIGRATION ERROR: file_transport requires an id or a name";
        }

        $job->{file_transport_id} = $transport->file_transport_id;
        $job->{filename}          = $ft->{filename};

        # The transport's own download_directory is never TT-rendered, but a
        # job's `path` override always is - so any directory override here,
        # markup or not, is safe to carry over as `path` unconditionally.
        $job->{path} = $ft->{directory} if defined $ft->{directory} && length $ft->{directory};

        delete $job->{file_transport};
    }
    elsif ( my $sftp = $job->{sftp} ) {
        my $transport = Koha::File::Transport->new(
            {
                name               => "PatronsImporterAdvanced: " . ( $job->{name} // 'unnamed job' ),
                transport          => 'sftp',
                host               => $sftp->{host},
                port               => $sftp->{port} || 22,
                user_name          => $sftp->{username},
                password           => $sftp->{password},
                auth_mode          => 'password',
                download_directory => $sftp->{directory},
            }
        )->store;

        $job->{file_transport_id} = $transport->id;
        $job->{filename}          = $sftp->{filename};
        delete $job->{sftp};
    }
    elsif ( my $local = $job->{local} ) {

        # Koha::File::Transport never runs Template Toolkit rendering on
        # download_directory, but the job-level `path` override does get
        # process_tt'd on every fetch - so a directory containing TT markup
        # must migrate to the job's own `path` key to keep working.
        my $directory        = $local->{directory};
        my $directory_has_tt = defined $directory && $directory =~ /\[%/;

        my $transport = Koha::File::Transport->new(
            {
                name               => "PatronsImporterAdvanced: " . ( $job->{name} // 'unnamed job' ),
                transport          => 'local',
                auth_mode          => 'noauth',
                download_directory => $directory_has_tt ? undef : $directory,
            }
        )->store;

        $job->{file_transport_id} = $transport->id;
        $job->{filename}          = $local->{filename};
        $job->{path}              = $directory if $directory_has_tt;
        delete $job->{local};
    }

    return $job;
}

=head3 _test_job_transport

Test the configured file transport for a single job. Returns a hashref with
C<ok> (boolean) and, on failure, an C<error> string built from the
transport's recorded messages.

=cut

sub _test_job_transport {
    my ( $self, $job ) = @_;

    my $transport = Koha::File::Transports->find( $job->{file_transport_id} );
    return { ok => 0, error => "No such file_transport_id: $job->{file_transport_id}" } unless $transport;

    # Some Koha versions' SFTP transport dies rather than returning false on
    # failure (e.g. Koha 25.11, missing JSON import) - catch that too, not
    # just a false return, so a bad connection is reported per-job instead
    # of crashing the whole "Test connections" button.
    my $ok = try { $transport->test_connection } catch { 0 };
    return { ok => 1 } if $ok;

    my $error = join( '; ', map { $_->message } @{ $transport->object_messages } );
    return { ok => 0, error => $error || 'Unknown error' };
}

=head3 find_file_transport

    my $transport = $plugin->find_file_transport($job);

Returns the Koha::File::Transport referenced by a job's 'file_transport' block without connecting to it. Dies if the block has no filename, or names no transport or more than one.

=cut

sub find_file_transport {
    my ( $self, $job ) = @_;
    my $conf = $job->{file_transport};

    die "Patrons Importer - FILE TRANSPORT ERROR: file_transport requires a filename"
      unless ref $conf eq 'HASH' && defined $conf->{filename} && length $conf->{filename};

    my $transport;
    if ( $conf->{id} ) {
        $transport = Koha::File::Transports->find( $conf->{id} );
        die "Patrons Importer - FILE TRANSPORT ERROR: No file transport found with id $conf->{id}"
          unless $transport;
    }
    elsif ( $conf->{name} ) {
        my $transports = Koha::File::Transports->search( { name => $conf->{name} } );
        my $count      = $transports->count;
        die "Patrons Importer - FILE TRANSPORT ERROR: No file transport found named '$conf->{name}'"
          unless $count;
        die "Patrons Importer - FILE TRANSPORT ERROR: $count file transports are named '$conf->{name}', use id instead"
          if $count > 1;
        $transport = $transports->next;
    }
    else {
        die "Patrons Importer - FILE TRANSPORT ERROR: file_transport requires an id or a name";
    }

    return $transport;
}

=head3 migrate_sftp_to_file_transports

    my $report = $plugin->migrate_sftp_to_file_transports();

Replaces the 'sftp' block of every job with a 'file_transport' block, creating one Koha file
transport per distinct host, port, username and password. Only the sftp blocks of the stored
YAML are rewritten, the rest of the text is left as is. Saves the configuration and returns the
transports with the jobs that now use them. Dies without saving if the YAML text can't be
matched to the parsed configuration.

=cut

sub migrate_sftp_to_file_transports {
    my ($self) = @_;

    my $yaml = Koha::Encryption->new->decrypt_hex( $self->retrieve_data('configuration') );
    my $jobs = $self->get_configuration();
    die "Patrons Importer - MIGRATION ERROR: the configuration is not a list of jobs"
      unless ref $jobs eq 'ARRAY';

    # The configuration textarea saves CRLF line endings, keep whatever the configuration uses
    my $eol   = $yaml =~ /\r\n/ ? "\r\n" : "\n";
    my @lines = map { s/\r$//r } split( /\n/, $yaml, -1 );

    my $items = _top_level_items( \@lines, scalar @$jobs );

    # Pair each job's sftp settings with its block of text, and make sure the two agree
    # before anything is created or changed
    my @sftp_jobs;
    for my $i ( 0 .. $#$jobs ) {
        my $job   = $jobs->[$i];
        my $name  = ref $job eq 'HASH' && defined $job->{name} ? $job->{name} : "#" . ( $i + 1 );
        my $sftp  = ref $job eq 'HASH' ? $job->{sftp} : undef;
        my $block = _find_sftp_block( \@lines, $items->[$i], $name );
        my $mismatch =
          "Patrons Importer - MIGRATION ERROR: could not match the sftp block for job '$name' "
          . "to the parsed configuration, migrate it by hand";

        if ( ref $sftp ne 'HASH' ) {
            die $mismatch if $block;
            next;
        }
        die $mismatch unless $block && _deep_eq( _parse_sftp_block( $block, $name ), $sftp );

        die "Patrons Importer - MIGRATION ERROR: job '$name' has both sftp and file_transport settings, "
          . "migrate it by hand"
          if exists $job->{file_transport};
        foreach my $key (qw(host username password filename)) {
            die "Patrons Importer - MIGRATION ERROR: job '$name' has no sftp $key"
              unless defined $sftp->{$key} && length $sftp->{$key};
        }
        die "Patrons Importer - MIGRATION ERROR: job '$name' has a non-numeric sftp port"
          if defined $sftp->{port} && $sftp->{port} !~ /^\d+$/;

        push( @sftp_jobs, { index => $i, name => $name, sftp => $sftp, block => $block } );
    }

    # Group the jobs by connection, in the order the connections first appear
    my ( @groups, %group_for );
    foreach my $sftp_job (@sftp_jobs) {
        my $sftp = $sftp_job->{sftp};
        my $key  = join( "\0", $sftp->{host}, $sftp->{port} // 22, $sftp->{username}, $sftp->{password} );
        unless ( $group_for{$key} ) {
            $group_for{$key} = { sftp => $sftp, jobs => [] };
            push( @groups, $group_for{$key} );
        }
        push( @{ $group_for{$key}->{jobs} }, $sftp_job );
    }

    # A directory shared by every job of a group moves to the transport, unless it holds
    # template toolkit markup, which Koha wouldn't render
    foreach my $group (@groups) {
        my @directories      = map { _normalize_dir( $_->{sftp}->{directory} ) } @{ $group->{jobs} };
        my $common_directory = $directories[0];
        $common_directory = undef
          if !defined $common_directory
          || !length $common_directory
          || index( $common_directory, '[%' ) != -1
          || grep { !defined $_ || $_ ne $common_directory } @directories;

        my ( $transport, $created ) = _find_or_create_transport( $group->{sftp}, $common_directory );
        $group->{transport} = $transport;
        $group->{created}   = $created;
    }

    # Rewrite the blocks, from the last one to the first so the earlier line numbers stay valid
    my ( @report, %expected );
    foreach my $group (@groups) {
        my $transport           = $group->{transport};
        my $transport_directory = _normalize_dir( $transport->download_directory );
        my @report_jobs;

        foreach my $sftp_job ( @{ $group->{jobs} } ) {
            my $sftp      = $sftp_job->{sftp};
            my $directory = $sftp->{directory};
            my $has_directory     = defined $directory && length $directory;
            my $directory_dropped = $has_directory
              && defined $transport_directory
              && _normalize_dir($directory) eq $transport_directory;

            $sftp_job->{transport_id}      = $transport->id;
            $sftp_job->{directory_dropped} = $directory_dropped;

            my %expected_block = %$sftp;
            delete @expected_block{qw(host username password port)};
            delete $expected_block{directory} if $directory_dropped;
            $expected_block{id} = $transport->id;
            $expected{ $sftp_job->{index} } = \%expected_block;

            push( @report_jobs, { name => $sftp_job->{name}, directory_kept => $has_directory && !$directory_dropped ? 1 : 0 } );
        }

        push( @report, { transport => $transport, created => $group->{created}, jobs => \@report_jobs } );
    }

    foreach my $sftp_job ( sort { $b->{block}->{start} <=> $a->{block}->{start} } @sftp_jobs ) {
        my $block = $sftp_job->{block};
        my @new_lines = (
            ( ' ' x $block->{indent} ) . 'file_transport:' . ( $block->{trailing_comment} ? " $block->{trailing_comment}" : q{} ),
            ( ' ' x $block->{child_indent} ) . "id: $sftp_job->{transport_id}",
        );
        foreach my $entry ( @{ $block->{entries} } ) {
            my $key = $entry->{key} // q{};
            next if $key eq 'host' || $key eq 'username' || $key eq 'password' || $key eq 'port';
            next if $key eq 'directory' && $sftp_job->{directory_dropped};
            push( @new_lines, @{ $entry->{lines} } );
        }
        splice( @lines, $block->{start}, $block->{end} - $block->{start} + 1, @new_lines );
    }
    my $new_yaml = join( $eol, @lines );

    # Make sure the rewritten text parses to the same jobs, with only the sftp blocks changed
    my $new_jobs = eval { YAML::XS::Load( Encode::encode_utf8($new_yaml) ) };
    die "Patrons Importer - MIGRATION ERROR: the rewritten configuration is not valid YAML, nothing was saved: $@"
      unless ref $new_jobs eq 'ARRAY';
    die "Patrons Importer - MIGRATION ERROR: the rewritten configuration has a different number of jobs, nothing was saved"
      unless @$new_jobs == @$jobs;
    for my $i ( 0 .. $#$jobs ) {
        my %old = ref $jobs->[$i] eq 'HASH'     ? %{ $jobs->[$i] }     : ();
        my %new = ref $new_jobs->[$i] eq 'HASH' ? %{ $new_jobs->[$i] } : ();
        my $ok = $expected{$i} ? !exists $new{sftp} && _deep_eq( $new{file_transport}, $expected{$i} ) : 1;
        delete @old{qw(sftp file_transport)};
        delete @new{qw(sftp file_transport)};
        die "Patrons Importer - MIGRATION ERROR: the rewritten configuration differs from the original for job "
          . ( $i + 1 )
          . " in more than its sftp block, nothing was saved"
          unless $ok && _deep_eq( \%old, \%new );
    }

    $self->save_configuration($new_yaml) if @sftp_jobs;

    return \@report;
}

# Returns the line range and key indentation of each top level list item, so a job's sftp
# block can be matched to the job by position rather than by searching the whole text
sub _top_level_items {
    my ( $lines, $count ) = @_;

    my ( @items, $indent );
    for my $i ( 0 .. $#$lines ) {
        next unless $lines->[$i] =~ /^([ ]*)-(?:([ ]+)\S|$)/;
        my $dash_indent = length $1;
        my $spaces      = length( $2 // ' ' );
        $indent //= $dash_indent;
        next unless $dash_indent == $indent;

        $items[-1]->{last} = $i - 1 if @items;
        push( @items, { first => $i, last => $#$lines, key_indent => $dash_indent + 1 + $spaces } );
    }

    die "Patrons Importer - MIGRATION ERROR: found "
      . scalar(@items)
      . " jobs in the configuration text but $count in the parsed configuration, migrate it by hand"
      unless @items == $count;

    return \@items;
}

# Returns a job's sftp block split into entries ( a key line plus its continuation lines ),
# so a whole value can be dropped or kept even when it spans several lines
sub _find_sftp_block {
    my ( $lines, $item, $name ) = @_;

    my $key_indent = $item->{key_indent};
    my @matches    = grep { $lines->[$_] =~ /^[ ]{$key_indent}sftp:[ ]*(?:#.*)?$/ } $item->{first} .. $item->{last};
    return unless @matches;
    die "Patrons Importer - MIGRATION ERROR: job '$name' has more than one sftp block, migrate it by hand"
      if @matches > 1;

    my $start = $matches[0];
    my ($trailing_comment) = $lines->[$start] =~ /sftp:[ ]*(#.*)$/;

    # The block runs until the next non-blank line that isn't indented deeper than the key
    my $end = $start;
    for my $i ( $start + 1 .. $item->{last} ) {
        next unless $lines->[$i] =~ /\S/;
        last unless $lines->[$i] =~ /^[ ]{$key_indent}[ ]+\S/;
        $end = $i;
    }
    return unless $end > $start;

    my ($child_indent) = map { /^([ ]*)\S/ ? length $1 : () } @{$lines}[ $start + 1 .. $end ];
    my $mismatch = "Patrons Importer - MIGRATION ERROR: could not match the sftp block for job '$name' "
      . "to the parsed configuration, migrate it by hand";

    my @entries;
    for my $i ( $start + 1 .. $end ) {
        my $line = $lines->[$i];
        if ( $line =~ /^[ ]{$child_indent}(\S)/ ) {
            if ( $1 eq '#' ) {
                push( @entries, { key => undef, lines => [$line] } );
            }
            else {
                my ( $double, $single, $bare ) = $line =~ /^[ ]*(?:"([^"]*)"|'([^']*)'|([^\s#'"][^:]*?))[ ]*:(?:[ ]|$)/;
                my $key = $double // $single // $bare;
                die $mismatch unless defined $key;
                push( @entries, { key => $key, lines => [$line] } );
            }
        }
        else {
            die $mismatch unless @entries;
            push( @{ $entries[-1]->{lines} }, $line );
        }
    }

    return {
        start            => $start,
        end              => $end,
        indent           => $key_indent,
        child_indent     => $child_indent,
        trailing_comment => $trailing_comment,
        entries          => \@entries,
    };
}

# Parses an sftp block on its own, so it can be compared to the job's parsed settings
sub _parse_sftp_block {
    my ( $block, $name ) = @_;

    my @lines = ( 'sftp:', map { @{ $_->{lines} } } @{ $block->{entries} } );
    my $text  = join( "\n", map { my $l = $_; $l =~ s/^[ ]{$block->{indent}}//; $l } @lines );

    my $data = try { YAML::XS::Load( Encode::encode_utf8($text) ) } catch { undef };
    die "Patrons Importer - MIGRATION ERROR: could not match the sftp block for job '$name' "
      . "to the parsed configuration, migrate it by hand"
      unless ref $data eq 'HASH' && ref $data->{sftp} eq 'HASH';

    return $data->{sftp};
}

sub _deep_eq {
    my ( $x, $y ) = @_;

    return 0 if ( ref $x ) ne ( ref $y );
    if ( ref $x eq 'HASH' ) {
        return 0 unless keys %$x == keys %$y;
        return 0 if grep { !exists $y->{$_} || !_deep_eq( $x->{$_}, $y->{$_} ) } keys %$x;
        return 1;
    }
    if ( ref $x eq 'ARRAY' ) {
        return 0 unless @$x == @$y;
        return 0 if grep { !_deep_eq( $x->[$_], $y->[$_] ) } 0 .. $#$x;
        return 1;
    }
    return 1 if !defined $x && !defined $y;
    return 0 if !defined $x || !defined $y;
    return "$x" eq "$y" ? 1 : 0;
}

# Koha adds a trailing slash to a transport's download directory when it is stored
sub _normalize_dir {
    my ($dir) = @_;

    return unless defined $dir;
    $dir =~ s{(.)/+$}{$1};
    return $dir;
}

sub _transport_name {
    my ($sftp) = @_;

    my $port = $sftp->{port} // 22;
    my $base = substr( "$sftp->{username}\@$sftp->{host}" . ( $port == 22 ? q{} : ":$port" ), 0, 75 );
    my $name = $base;
    my $n    = 1;
    $name = $base . ' (' . ++$n . ')' while Koha::File::Transports->search( { name => $name } )->count;

    return $name;
}

# Reuses an existing transport for the same connection, so running the migration again
# doesn't create duplicates. Never changes a transport it didn't create.
sub _find_or_create_transport {
    my ( $sftp, $common_directory ) = @_;

    my $port       = $sftp->{port} // 22;
    my $transports = Koha::File::Transports->search(
        {
            transport => 'sftp',
            auth_mode => 'password',
            host      => $sftp->{host},
            port      => $port,
            user_name => $sftp->{username},
        },
        { order_by => 'file_transport_id' }
    );
    while ( my $transport = $transports->next ) {
        my $password = try { $transport->plain_text_password } catch { undef };
        return ( $transport, 0 ) if defined $password && $password eq $sftp->{password};
    }

    my $transport = Koha::File::Transport->new(
        {
            name               => _transport_name($sftp),
            host               => $sftp->{host},
            port               => $port,
            transport          => 'sftp',
            user_name          => $sftp->{username},
            password           => $sftp->{password},
            auth_mode          => 'password',
            download_directory => $common_directory,
        }
    )->store;

    return ( $transport, 1 );
}

=head3 get_configuration

=cut

sub get_configuration {
    my ($self) = @_;

    my $configuration = Koha::Encryption->new->decrypt_hex(
        $self->retrieve_data('configuration') );

    my $data = eval { YAML::XS::Load( Encode::encode_utf8($configuration) ); };
    if ($@) {
        die "CRITICAL ERROR: Unable to parse yaml `$configuration` : $@";
    }

    return $data;
}

=head3 get_transformers

    my $transformers = $plugin->get_transformers();

Returns the transformer subroutines defined in koha-conf.xml, keyed by name. Dies if one of them doesn't compile.

=cut

sub get_transformers {
    my ($self) = @_;

    # Load transformation subroutines from kaho-conf.xml. KeyAttr is empty so XML::Simple
    # doesn't fold the rest of the file on name attributes and warn about the duplicates
    my $conf_file = Koha::Config->guess_koha_conf;
    my $xml       = XMLin(
        $conf_file,
        ForceArray    => 0,
        KeyAttr       => [],
        SuppressEmpty => undef,
    );

    my $koha_conf_data = $xml->{config}->{patrons_importer_advanced};
    my $transformers   = $koha_conf_data->{transformers} || {};
    foreach my $sub_name ( keys %$transformers ) {
        my $code   = $transformers->{$sub_name};
        my $subref = eval $code;
        die "ERROR IN $sub_name: $@" if $@;
        $transformers->{$sub_name} = $subref;
    }

    return $transformers;
}

=head3 validate_configuration

    my $result = $plugin->validate_configuration( $yaml, { transformers => $transformers } );

Checks a configuration YAML text without saving it. Returns { errors => [ { path, line, location, message } ], data => $parsed, valid_columns => [...] }, errors sorted by line.

=cut

sub validate_configuration {
    my ( $self, $yaml, $options ) = @_;
    $options //= {};

    my $data = eval { YAML::XS::Load( Encode::encode_utf8( $yaml // q{} ) ) };
    if ($@) {
        my $error = "$@";
        my ($problem) = $error =~ /The problem:\s*(.*?)\s*was found at/s;
        my ($line)    = $error =~ /line: (\d+)/;
        $problem //= $error =~ s/^YAML::XS::Load Error:\s*//r =~ s/\s+at \S+ line \d+\.?\s*$//r;
        return {
            errors => [ { path => '/', line => $line, location => undef, message => "YAML syntax error: $problem" } ],
            data   => undef,
        };
    }

    my $outline = outline($yaml);
    my @errors;

    foreach my $duplicate ( @{ duplicate_keys($outline) } ) {
        my $parent = $duplicate->{path} eq '/' ? q{} : $duplicate->{path};
        push(
            @errors,
            {
                path    => "$parent/" . pointer_segment( $duplicate->{key} ),
                message => "Duplicate key '$duplicate->{key}', only the last one is used (first on line $duplicate->{first_line})",
            }
        );
    }

    my $validator = JSON::Validator->new->schema( YAML::XS::Load( $self->mbf_read('configuration_schema.yaml') ) );
    push( @errors, _schema_errors( $validator->validate($data) ) );

    my $extended     = C4::Context->preference('ExtendedPatronAttributes');
    my %valid_column = map { $_ => 1 } Koha::Patrons::Import->new->set_column_keys($extended);

    # Without the transformers nothing can be checked against them, so report the load
    # failure once instead of flagging every transformer column
    my $transformers = $options->{transformers};
    unless ($transformers) {
        $transformers = eval { $self->get_transformers() };
        if ($@) {
            my $error = "$@" =~ s/\s+$//r;
            push( @errors, { path => '/', message => "The transformers in koha-conf.xml could not be loaded: $error" } );
            $transformers = undef;
        }
    }

    my $check_transformer = sub {
        my ( $name, $path ) = @_;
        return unless $transformers;
        return if defined $name && !ref $name && $transformers->{$name};
        my $defined = %$transformers ? " (defined: " . join( ', ', sort keys %$transformers ) . ")" : q{};
        push( @errors, { path => $path, message => "No transformer named '" . ( $name // q{} ) . "' is defined in koha-conf.xml$defined" } );
    };

    my $check_code = sub {
        my ( $output, $value, $path ) = @_;
        $value //= q{};
        if ( $output eq 'categorycode' && !Koha::Patron::Categories->find($value) ) {
            push( @errors, { path => $path, message => "Patron category '$value' does not exist" } );
        }
        elsif ( $output eq 'branchcode' && !Koha::Libraries->find($value) ) {
            push( @errors, { path => $path, message => "Library '$value' does not exist" } );
        }
    };

    my %known_column_key = map { $_ => 1 } qw(output static input prefix padding length mapping transformer name);
    my %job_line;

    my @jobs = ref $data eq 'ARRAY' ? @$data : ();
    foreach my $i ( 0 .. $#jobs ) {
        my $job = $jobs[$i];
        next unless ref $job eq 'HASH';
        my $p = "/$i";

        my $name = $job->{name};
        if ( defined $name && !ref $name ) {
            if ( exists $job_line{$name} ) {
                push( @errors, { path => "$p/name", message => "Another job is also named '$name' (line $job_line{$name})" } );
            }
            else {
                $job_line{$name} = line_for_path( $outline, "$p/name" ) // '?';
            }
        }

        # An unknown type is already reported by the schema, nothing else can be checked for it
        my $type = $job->{type} // 'record';
        next unless !ref $type && ( $type eq 'record' || $type eq 'photo' );

        # file_transport_id is what the importer fetches from, the other blocks are legacy
        # ones that are migrated to it on upgrade. Photo jobs are new, so they have no legacy form.
        if ( $type eq 'photo' ) {
            push( @errors, { path => $p, message => "Photo job has no file source, add a file_transport_id" } )
              unless $job->{file_transport_id};
        }
        else {
            push( @errors, { path => $p, message => "Job has no file source, add a file_transport_id (or a legacy local, file_transport or sftp block)" } )
              unless $job->{file_transport_id} || grep { ref $job->{$_} eq 'HASH' } qw(local file_transport sftp);
        }

        if ( defined $job->{file_transport_id} && !ref $job->{file_transport_id} && !Koha::File::Transports->find( $job->{file_transport_id} ) ) {
            push( @errors, { path => "$p/file_transport_id", message => "No file transport found with id $job->{file_transport_id}" } );
        }

        if ( defined $job->{run_on_dow} && $job->{run_on_dow} !~ /^\s*[0-6](\s*,\s*[0-6])*\s*$/ ) {
            push(
                @errors,
                {
                    path    => "$p/run_on_dow",
                    message => "run_on_dow must be weekday numbers separated by commas, Sunday is 0, for example 1,2,3,4,5",
                }
            );
        }

        if ( $type eq 'photo' ) {
            my $matchpoint = $job->{matchpoint};
            if ( !defined $matchpoint || ref $matchpoint || !length $matchpoint ) {
                push( @errors, { path => "$p/matchpoint", message => "Missing required key 'matchpoint'" } );
            }
            elsif ( $matchpoint ne 'cardnumber' && $matchpoint ne 'userid' ) {
                my ($code) = $matchpoint =~ /^patron_attribute_(.+)$/;
                my $attribute_type = $code ? Koha::Patron::Attribute::Types->find($code) : undef;
                if ( !$code ) {
                    push(
                        @errors,
                        { path => "$p/matchpoint", message => "matchpoint '$matchpoint' must be cardnumber, userid or patron_attribute_<code>" }
                    );
                }
                elsif ( !$attribute_type || !$attribute_type->unique_id ) {
                    push(
                        @errors,
                        {
                            path    => "$p/matchpoint",
                            message => "matchpoint '$matchpoint' needs the patron attribute type '$code' to exist and be a unique identifier",
                        }
                    );
                }
            }
            next;
        }

        # Record jobs are checked in full below. The schema can't require these for them only.
        foreach my $required (qw(parameters columns)) {
            push( @errors, { path => "$p/$required", message => "Missing required key '$required'" } )
              unless exists $job->{$required};
        }

        $check_transformer->( $job->{post_import_transformer}, "$p/post_import_transformer" )
          if exists $job->{post_import_transformer};

        # A missing filename is already reported by the schema
        if ( ref $job->{file_transport} eq 'HASH' && defined $job->{file_transport}->{filename} ) {
            try { $self->find_file_transport($job) }
            catch {
                my $message = "$_" =~ s/^Patrons Importer - FILE TRANSPORT ERROR: //r =~ s/\s+at \S+ line \d+\.?\s*$//r;
                push( @errors, { path => "$p/file_transport", message => $message } );
            };
        }

        if ( ref $job->{local} eq 'HASH' && defined $job->{local}->{directory} && !-d $job->{local}->{directory} ) {
            push(
                @errors,
                { path => "$p/local/directory", message => "Directory '$job->{local}->{directory}' does not exist on this server" }
            );
        }

        # The same csv options parse the configured header and the file, so a bad option
        # also means the header can't be checked
        my $csv_options = ref $job->{csv_options} eq 'HASH' ? $job->{csv_options} : {};
        my $csv = eval { Text::CSV->new( { binary => 1, %$csv_options } ) };
        unless ($csv) {
            my $reason = $@ ? "$@" =~ s/\s+at \S+ line \d+\.?\s*$//r : scalar Text::CSV->error_diag;
            push( @errors, { path => "$p/csv_options", message => "csv_options are not valid: $reason" } );
        }

        # Text::CSV accepts a multi character sep_char, which splits nothing. The usual
        # mistake is '\t' in single quotes, which is a backslash and a t rather than a tab.
        my $sep_char = $csv_options->{sep_char};
        if ( defined $sep_char && !ref $sep_char && length $sep_char != 1 ) {
            my $hint = $sep_char eq '\t' ? ', use double quotes ( "\t" ) for a tab' : q{};
            push( @errors, { path => "$p/csv_options/sep_char", message => "sep_char must be a single character$hint" } );
            $csv = undef;
        }

        my %in_header;
        my $header = ref $job->{file} eq 'HASH' ? $job->{file}->{header} : undef;
        if ( $csv && defined $header && length $header && !ref $header && $csv->parse($header) ) {
            %in_header = map { $_ => 1 } $csv->fields;
        }
        my $not_in_header = sub {
            my ($field) = @_;
            return "'$field' is not in the configured header (header: " . join( ', ', sort keys %in_header ) . ")";
        };

        if ( %in_header && ref $job->{skip_incoming} eq 'HASH' ) {
            foreach my $field ( sort keys %{ $job->{skip_incoming} } ) {
                push( @errors, { path => "$p/skip_incoming/" . pointer_segment($field), message => $not_in_header->($field) } )
                  unless $in_header{$field};
            }
        }

        my $parameters = ref $job->{parameters} eq 'HASH' ? $job->{parameters} : {};
        my $matchpoint = $parameters->{matchpoint};
        push( @errors, { path => "$p/parameters/matchpoint", message => "Missing required key 'matchpoint'" } )
          if ref $job->{parameters} eq 'HASH' && !defined $matchpoint;
        if ( defined $matchpoint && !ref $matchpoint ) {
            my $known =
                 $matchpoint eq 'cardnumber'
              || $matchpoint eq 'userid'
              || ( $extended && Koha::Patron::Attribute::Types->find($matchpoint) );
            push(
                @errors,
                {
                    path    => "$p/parameters/matchpoint",
                    message => "matchpoint '$matchpoint' must be cardnumber, userid or a patron attribute type code",
                }
            ) unless $known;
        }
        if ( ref $parameters->{preserve_fields} eq 'ARRAY' ) {
            my @fields = @{ $parameters->{preserve_fields} };
            foreach my $k ( 0 .. $#fields ) {
                my $field = $fields[$k] // q{};
                push( @errors, { path => "$p/parameters/preserve_fields/$k", message => _not_a_column($field) } )
                  unless $valid_column{$field};
            }
        }
        if ( ref $parameters->{defaults} eq 'HASH' ) {
            foreach my $field ( sort keys %{ $parameters->{defaults} } ) {
                push( @errors, { path => "$p/parameters/defaults/" . pointer_segment($field), message => _not_a_column($field) } )
                  unless $valid_column{$field};
            }
        }

        if ( ref $job->{delete_incoming} eq 'ARRAY' ) {
            my @criteria = @{ $job->{delete_incoming} };
            foreach my $k ( 0 .. $#criteria ) {
                my $criterion = $criteria[$k];
                next unless ref $criterion eq 'HASH' && defined $criterion->{field} && !ref $criterion->{field};
                push( @errors, { path => "$p/delete_incoming/$k/field", message => _not_a_column( $criterion->{field} ) } )
                  unless $valid_column{ $criterion->{field} };
            }
        }

        my @columns = ref $job->{columns} eq 'ARRAY' ? @{ $job->{columns} } : ();
        my %output_line;
        foreach my $k ( 0 .. $#columns ) {
            my $column = $columns[$k];
            my $cp     = "$p/columns/$k";
            unless ( ref $column eq 'HASH' ) {
                push(
                    @errors,
                    { path => $cp, message => "Column must be a mapping with output and one of static, input, mapping or transformer" }
                );
                next;
            }

            # The import loop tries static, input, mapping then transformer, so the first one
            # present is the one that runs
            my @kinds = grep { exists $column->{$_} } qw(static input mapping transformer);
            my $kind  = $kinds[0];
            if ( @kinds != 1 ) {
                my $found = @kinds ? "found: " . join( ', ', @kinds ) : "found none";
                push( @errors, { path => $cp, message => "Column needs exactly one of static, input, mapping or transformer ($found)" } );
            }

            foreach my $key ( sort keys %$column ) {
                push( @errors, { path => "$cp/" . pointer_segment($key), message => "Unknown key '$key' in column" } )
                  unless $known_column_key{$key};
            }

            my $output = $column->{output};
            if ( $kind && $kind ne 'transformer' ) {
                if ( !defined $output || ref $output || !length $output ) {
                    push( @errors, { path => $cp, message => "Column has no output" } );
                    $output = undef;
                }
                else {
                    push( @errors, { path => "$cp/output", message => _not_a_column($output) } ) unless $valid_column{$output};
                    if ( exists $output_line{$output} ) {
                        push(
                            @errors,
                            {
                                path    => "$cp/output",
                                message => "Output '$output' is also set by the column on line $output_line{$output}, only the last one is used",
                            }
                        );
                    }
                    else {
                        $output_line{$output} = line_for_path( $outline, "$cp/output" ) // '?';
                    }
                }
            }

            if ( $kind && $kind ne 'input' && grep { exists $column->{$_} } qw(prefix padding length) ) {
                push( @errors, { path => $cp, message => "prefix, padding and length only apply to input columns" } );
            }
            if ( defined $column->{length} && $column->{length} !~ /^\d+$/ ) {
                push( @errors, { path => "$cp/length", message => "length must be a whole number" } );
            }

            if ( $kind && $kind eq 'input' && %in_header && !$in_header{ $column->{input} // q{} } ) {
                push( @errors, { path => "$cp/input", message => $not_in_header->( $column->{input} // q{} ) } );
            }
            elsif ( $kind && $kind eq 'static' && defined $output ) {
                $check_code->( $output, $column->{static}, "$cp/static" );
            }
            elsif ( $kind && $kind eq 'mapping' ) {
                my $mapping = $column->{mapping};
                if ( ref $mapping ne 'HASH' ) {
                    push( @errors, { path => "$cp/mapping", message => "mapping needs a source column and a map of input values to output values" } );
                }
                else {
                    my $source = $mapping->{source};
                    if ( !defined $source || ref $source || !length $source ) {
                        push( @errors, { path => "$cp/mapping", message => "mapping needs a source column" } );
                    }
                    elsif ( %in_header && !$in_header{$source} ) {
                        push( @errors, { path => "$cp/mapping/source", message => $not_in_header->($source) } );
                    }

                    my $map = $mapping->{map};
                    if ( ref $map ne 'HASH' || grep { ref } values %$map ) {
                        push( @errors, { path => "$cp/mapping/map", message => "mapping needs a map of input values to output values" } );
                    }
                    elsif ( defined $output ) {
                        $check_code->( $output, $map->{$_}, "$cp/mapping/map/" . pointer_segment($_) ) for sort keys %$map;
                    }
                }
            }
            elsif ( $kind && $kind eq 'transformer' ) {
                $check_transformer->( $column->{transformer}, "$cp/transformer" );
            }
        }
    }

    foreach my $error (@errors) {
        $error->{line} //= line_for_path( $outline, $error->{path} );
        $error->{location} = _describe_path( $data, $error->{path} );
    }
    @errors = sort { ( $a->{line} // ~0 ) <=> ( $b->{line} // ~0 ) || $a->{path} cmp $b->{path} } @errors;

    return { errors => \@errors, data => $data, valid_columns => [ sort keys %valid_column ] };
}

sub _not_a_column {
    my ($field) = @_;

    return "'$field' is not a column the patron import accepts";
}

# Turns JSON::Validator's errors into the same { path, message } shape as the other checks,
# with wording a librarian can act on
sub _schema_errors {
    my (@validator_errors) = @_;

    my %type_name = ( object => 'a mapping', array => 'a list', string => 'text', integer => 'a number', number => 'a number', null => 'nothing', boolean => 'true or false' );

    my @errors;
    foreach my $error (@validator_errors) {
        my $path    = $error->path;
        my $message = $error->message;

        if ( $message =~ /^Properties not allowed: (.*)\.$/ ) {
            push( @errors, { path => "$path/" . pointer_segment($_), message => "Unknown key '$_'" } ) for split( /, /, $1 );
        }
        elsif ( $message =~ /^Missing property\.$/ ) {
            my ($key) = ( pointer_segments($path) )[-1];
            push( @errors, { path => $path, message => "Missing required key '$key'" } );
        }
        elsif ( $message =~ /^Not in enum list: (.*)\.$/ ) {
            push( @errors, { path => $path, message => "Must be one of $1" } );
        }
        elsif ( $message =~ /^Expected (\S+) - got (\S+)\.$/ ) {
            my ( $expected, $got ) = ( $1, $2 );
            $expected = join( ' or ', map { $type_name{$_} // $_ } split( /\//, $expected ) );
            push( @errors, { path => $path, message => "Expected $expected, got " . ( $type_name{$got} // $got ) } );
        }
        else {
            push( @errors, { path => $path, message => $message =~ s/\.$//r } );
        }
    }

    return @errors;
}

# "job 12 "PUSD" > column 14 > transformer" reads better than "/11/columns/13/transformer"
sub _describe_path {
    my ( $data, $path ) = @_;

    my @segments = pointer_segments($path);
    return unless @segments && $segments[0] =~ /^\d+$/ && ref $data eq 'ARRAY';

    my $index = shift @segments;
    my $job   = $data->[$index];
    my $name  = ref $job eq 'HASH' && defined $job->{name} && !ref $job->{name} ? qq{ "$job->{name}"} : q{};

    my @parts = ( 'job ' . ( $index + 1 ) . $name );
    if ( @segments >= 2 && $segments[0] eq 'columns' && $segments[1] =~ /^\d+$/ ) {
        push( @parts, 'column ' . ( $segments[1] + 1 ) );
        splice( @segments, 0, 2 );
    }
    push( @parts, join( '/', @segments ) ) if @segments;

    return join( ' > ', @parts );
}

=head3 cronjob_nightly

=cut

sub cronjob_nightly {
    my ( $self, $p ) = @_;

    my $data = $self->get_configuration();

    my $transformers = $self->get_transformers();

    # Problems the configuration page would have refused, or that were saved anyway
    my $yaml   = Koha::Encryption->new->decrypt_hex( $self->retrieve_data('configuration') );
    my $result = $self->validate_configuration( $yaml, { transformers => $transformers } );
    foreach my $error ( @{ $result->{errors} } ) {
        my @where = ( ( defined $error->{line} ? "line $error->{line}" : () ), ( $error->{location} // () ) );
        say "CONFIGURATION PROBLEM: " . ( @where ? join( ', ', @where ) . ': ' : q{} ) . $error->{message};
    }

    foreach my $job (@$data) {
        my $lock_name;
        my $lock_acquired = 0;
        try {
            next if $job->{disable};

            my $debug = $job->{debug} || 0;

            say "Working on job: $job->{name}" if $debug;

            my $run_on_dow = $job->{run_on_dow};
            if ( defined $run_on_dow ) {
                my $current_dow   = (localtime)[6];
                my $is_day_to_run = index( $run_on_dow, $current_dow ) != -1;
                if ($is_day_to_run) {
                    say "Running import, $current_dow is listed in $run_on_dow"
                      if $debug >= 1;
                }
                else {
                    say "Skipping import, $current_dow is listed in $run_on_dow"
                      if $debug >= 1;
                    next;
                }
            }

            # Guard against overlapping runs of the same job: frequent
            # scheduling means two cron ticks can otherwise both pass the
            # content-hash check before either records its run. MySQL user
            # lock names are limited to 64 characters, so hash longer ones.
            $lock_name = "PatronsImporterAdvanced:" . ( $job->{name} // 'unnamed job' );
            $lock_name = sha256_hex($lock_name) if length($lock_name) > 64;
            ($lock_acquired) =
              C4::Context->dbh->selectrow_array( q{SELECT GET_LOCK(?, 0)}, undef, $lock_name );
            unless ($lock_acquired) {
                say "JOB $job->{name} IS ALREADY RUNNING IN ANOTHER PROCESS, SKIPPING THIS RUN";
                next;
            }

            my $type = $job->{type} // 'record';
            if ( $type eq 'photo' ) {
                $self->_run_photo_job($job);
            }
            else {
                $self->_run_record_job( $job, $transformers );
            }

        }
        catch {
            say "JOB $job->{name} FAILED WITH THE ERROR: $_";
        }
        finally {
            # Always release the lock - success, failure, or skip partway
            # through - but never release one we did not acquire.
            C4::Context->dbh->selectrow_array( q{SELECT RELEASE_LOCK(?)}, undef, $lock_name )
              if $lock_acquired;
        };
    }
}

=head3 _run_record_job

Run a single C<type: record> (CSV patron import) job: download its source
file via the configured transport, apply column mapping/transformation,
skip re-importing unchanged content, hand the result to
C<Koha::Patrons::Import>, and record/report the outcome.

=cut

sub _run_record_job {
    my ( $self, $job, $transformers ) = @_;

    my $debug   = $job->{debug}   || 0;
    my $verbose = $job->{verbose} || 0;

    my $transport_id = $job->{file_transport_id};
    unless ($transport_id) {
        say "JOB $job->{name} HAS NO file_transport_id, SKIPPING";
        return;
    }

    my $transport = Koha::File::Transports->find($transport_id);
    unless ($transport) {
        say "JOB $job->{name} REFERENCES UNKNOWN file_transport_id $transport_id, SKIPPING";
        return;
    }

    my $filename       = process_tt( $job->{filename} );
    my $directory      = tempdir( CLEANUP => 1 );
    my $local_path     = "$directory/$filename";
    my $download_opts = $job->{path} ? { path => process_tt( $job->{path} ) } : {};

    $debug && say "Downloading '$filename' via transport #$transport_id to '$local_path'";

    # Some Koha versions' SFTP transport dies rather than returning
    # false on failure (e.g. Koha 25.11, missing JSON import) -
    # catch that too, not just a false return, so either failure
    # mode produces the same informative error below.
    my $downloaded = try { $transport->download_file( $filename, $local_path, $download_opts ) } catch { 0 };
    $downloaded
      or die "Patrons Importer - TRANSPORT ERROR: download failed for $filename: "
      . join( '; ', map { $_->message } @{ $transport->object_messages } );

    my $filepath = $local_path;

    # Write a header if needed
    if ( my $header = $job->{file}->{header} ) {
        my ( $new_tmp_fh, $new_tmp_filename ) = tempfile();
        binmode( $new_tmp_fh, ":utf8" );

        open my $new, '>:encoding(UTF-8)', $new_tmp_filename
          or die "$new_tmp_filename: $!";
        open my $old, '<:encoding(UTF-8)', $filepath
          or die "$filepath: $!";

        print {$new} "$header\n";
        print {$new} $_ while <$old>;
        close $new;

        $filepath = $new_tmp_filename;
    }

    my $content_hash = $self->_content_hash($filepath);
    unless ( $self->_job_should_run( $job->{name}, $content_hash ) ) {
        say "No changes since last run for job $job->{name}, skipping" if $debug || $verbose;
        return;
    }

    my $options = $job->{csv_options} || {};
    my $inputs = Text::CSV::Slurp->load( file => $filepath, %$options );

    my @output_data;
    foreach my $input (@$inputs) {
        $debug && say "WORKING ON " . Data::Dumper::Dumper($input);

        if ( $input->{disabled} ) {
            say "DISABLED, SKIPPING...";
            next;
        }

        my $skip = 0;
        foreach my $input_column ( keys %{ $job->{skip_incoming} } ) {
            my $values = $job->{skip_incoming}->{$input_column};
            foreach my $value (@$values) {
                if ( defined $input->{$input_column}
                    && $input->{$input_column} eq $value )
                {
                    $debug
                      && say
"SKIPPING: Row has column '$input_column' value of $value, skipping!";
                    $skip = 1;
                    last;
                }
            }
        }
        next if $skip;

        my $output = {};
        my $stash  = {};

        my $columns = $job->{columns};
        foreach my $column (@$columns) {
            my $output_column = $column->{output};
            say "NO OUPUT SPECIFIED FOR "
              . Data::Dumper::Dumper($column)
              unless $output;

            if ( defined $column->{static} ) {
                my $static_value = $column->{static};
                $output->{$output_column} = $static_value;
            }
            elsif ( defined $column->{input} ) {
                my $input_column = $column->{input};
                my $value        = $input->{$input_column} // q{};
                my $prefix       = $column->{prefix}       // q{};
                my $padding      = $column->{padding}      // q{};
                my $length       = $column->{length}       // 0;

                my $padding_length =
                  $length - length($prefix) - length($value);
                $padding_length = 0 if $padding_length < 0;
                $padding        = $padding x $padding_length;

                $value = $prefix . $padding . $value;
                $output->{$output_column} = $value;
            }
            elsif ( defined $column->{mapping} ) {
                my $mapping = $column->{mapping};
                my $source  = $mapping->{source};
                my $map     = $mapping->{map};

                my $input_value = $input->{$source};
                my $value       = $map->{$input_value};
                $output->{$output_column} = $value;
            }
            elsif ( defined $column->{transformer} ) {
                my $sub_name = $column->{transformer};
                my $sub      = $transformers->{$sub_name};
                die "NO TRANSFORMER NAMED $sub_name DEFINED"
                  unless $sub;

                try {
                    &$sub( $input, $output, $stash, $job );
                }
                catch {
                    warn
"Call to transformer $sub_name failed with errors: $_";
                };
            }
        }

        $debug && say "OUTPUT: " . Data::Dumper::Dumper($output);

        if ( $job->{delete_incoming} ) {
            my $criteria = $job->{delete_incoming};

            my $delete = 0;

            foreach my $c (@$criteria) {
                my $field      = $c->{field};
                my $value      = $c->{value};
                my $comparison = $c->{comparison};

                next
                  unless defined($field)
                  && defined($value)
                  && defined($comparison);

                if ( $comparison eq 'equals' ) {
                    $delete = 1
                      if defined( $output->{$field} )
                      && $output->{$field} eq $value;
                }
                elsif ( $comparison eq 'not_equals' ) {
                    $delete = 1
                      if defined( $output->{$field} )
                      && $output->{$field} ne $value;
                }

                say "DELETING $output->{cardnumber} BECAUSE "
                  . Data::Dumper::Dumper($c)
                  if $delete && $verbose;

                if ($delete) {
                    delete_if_found( $output, $job );
                }
                else {
                    push( @output_data, $output );
                }
            }

            delete_if_found( $output, $job ) if $delete;
        }
        else {
            push( @output_data, $output );
        }
    }

    my ( $tmp_fh, $tmp_filename ) = tempfile();
    binmode( $tmp_fh, ":utf8" );
    my $csv = Text::CSV::Slurp->create( input => \@output_data );
    print $tmp_fh $csv;
    close $tmp_fh;

    # Reopen file handle for reading
    my $handle;
    open( $handle, "<:encoding(UTF-8)", $tmp_filename ) or die $!;

    my $Import = Koha::Patrons::Import->new();
    my $params = $job->{parameters};
    my $return = $Import->import_patrons(
        {
            file => $handle,
            %$params,
        }
    );

    my $feedback    = $return->{feedback};
    my $errors      = $return->{errors};
    my $imported    = $return->{imported};
    my $overwritten = $return->{overwritten};
    my $alreadyindb = $return->{already_in_db};
    my $invalid     = $return->{invalid};
    my $total = $imported + $alreadyindb + $invalid + $overwritten;

    if ($verbose) {
        say q{};
        say "Import complete:";
        say "Imported:    $imported";
        say "Overwritten: $overwritten";
        say "Skipped:     $alreadyindb";
        say "Invalid:     $invalid";
        say "Total:       $total";
        say q{};
    }

    $self->_record_job_run(
        $job->{name}, $content_hash,
        { imported => $imported, overwritten => $overwritten, already_in_db => $alreadyindb, invalid => $invalid }
    );

    if ( my $email_conf = $job->{email_results} ) {

        $email_conf->{text_body} = qq{
Import complete for $job->{name}:
Imported:    $imported
Overwritten: $overwritten
Skipped:     $alreadyindb
Invalid:     $invalid
Total:       $total
        };

        my $email = Koha::Email->create($email_conf);

        try {
            $email->send_or_die();
        }
        catch {
            warn "ERROR: Failed to send email for job $job->{name}: $_";
        }
    }

    if ( $verbose > 1 ) {
        say "Errors:";
        say Data::Dumper::Dumper($errors);
    }

    if ( $verbose > 2 ) {
        say "Feedback:";
        say Data::Dumper::Dumper($feedback);
    }

    if ( $job->{post_import_transformer} ) {
        my $sub_name = $job->{post_import_transformer};
        my $sub      = $transformers->{$sub_name};
        die "NO TRANSFORMER NAMED $sub_name DEFINED"
          unless $sub;

        try {
            &$sub( \@output_data, $job );
        }
        catch {
            warn "Call to transformer $sub_name failed with errors: $_";
        };
    }
}

=head3 _resolve_photo_patron

Resolve a patron from a matchpoint field name ("cardnumber", "userid", or
"patron_attribute_<code>") and an identifier value. Mirrors Koha core Bug
43637's C<Koha::Patron::Image::Import::_resolve_patron> (independent
implementation, same algorithm - see the Phase 2 spec's "Forward
compatibility" section). Returns a C<Koha::Patron> or undef if nothing
matches.

=cut

sub _resolve_photo_patron {
    my ( $self, $matchpoint, $identifier ) = @_;

    return unless defined $identifier && length $identifier;

    return Koha::Patrons->find( { $matchpoint => $identifier } )
      if $matchpoint eq 'cardnumber' || $matchpoint eq 'userid';

    my ($code) = $matchpoint =~ /^patron_attribute_(.+)$/;
    return unless $code;

    my $attribute_type = Koha::Patron::Attribute::Types->find($code);
    return unless $attribute_type && $attribute_type->unique_id;

    my @borrowernumbers =
      Koha::Patron::Attributes->search( { code => $code, attribute => $identifier } )->get_column('borrowernumber');
    return unless @borrowernumbers == 1;

    return Koha::Patrons->find( $borrowernumbers[0] );
}

=head3 _import_photo

Validate, resize if needed, convert to PNG, and store an open filehandle
(positioned at the start) as the patron image for whichever patron
C<matchpoint>/C<identifier> resolves to. C<matchpoint> is one of
"cardnumber", "userid", or "patron_attribute_<code>". If C<dry_run> is
true, resolves and validates the image but does not store it.

Returns C<{ success => 1 }> on success, or C<{ error => $code }> on
failure: C<OVRSIZ> (over 2MB), C<CORERR> (GD could not read the image),
C<PATRON_NOT_FOUND>, or C<DBERR> (storing the image failed).

=cut

sub _import_photo {
    my ( $self, $args ) = @_;
    my ( $fh, $identifier, $matchpoint, $dry_run ) = @{$args}{qw( file identifier matchpoint dry_run )};

    my $size = -s $fh;
    return { error => 'OVRSIZ' } if $size > PHOTO_MAX_FILE_SIZE;

    my $srcimage = eval { GD::Image->new($fh) };
    return { error => 'CORERR' } unless defined $srcimage;

    my $patron = $self->_resolve_photo_patron( $matchpoint, $identifier );
    return { error => 'PATRON_NOT_FOUND' } unless $patron;

    my $imgfile = $self->_photo_to_png($srcimage);

    if ($dry_run) {
        say "DRY RUN: would store image for $matchpoint => $identifier (borrowernumber "
          . $patron->borrowernumber . ")";
        return { success => 1 };
    }

    my $image = $patron->image;
    $image ||= Koha::Patron::Image->new( { borrowernumber => $patron->borrowernumber } );
    $image->set( { mimetype => 'image/png', imagefile => $imgfile } );

    my $stored = eval { $image->store };
    return { error => 'DBERR' } if $@ || !$stored;

    return { success => 1 };
}

=head3 _photo_to_png

Convert a GD::Image to PNG bytes, resizing it first if either dimension
exceeds 200x300, preserving aspect ratio by scaling to whichever of the
two ratios (width or height) is smaller, so the result always fits within
the bounding box.

=cut

sub _photo_to_png {
    my ( $self, $srcimage ) = @_;

    my ( $width, $height ) = $srcimage->getBounds();
    return $srcimage->png() unless $width > PHOTO_MAX_WIDTH || $height > PHOTO_MAX_HEIGHT;

    my $width_ratio  = PHOTO_MAX_WIDTH / $width;
    my $height_ratio = PHOTO_MAX_HEIGHT / $height;
    my $scale        = $width_ratio < $height_ratio ? $width_ratio : $height_ratio;

    my $new_width  = sprintf( '%.0f', $width * $scale );
    my $new_height = sprintf( '%.0f', $height * $scale );

    my $resized = GD::Image->new( $new_width, $new_height, 1 );
    $resized->copyResampled( $srcimage, 0, 0, 0, 0, $new_width, $new_height, $width, $height );

    return $resized->png();
}

=head3 _is_safe_relative_path

Structural zip-slip guard: true if C<$path> is a relative path with no
".." component, no null byte, and is not an absolute path (unix "/..." or
windows "C:\..."). Independent implementation of the same check used by
C<Koha::ArticleRequest::ScanImport> and Koha core Bug 43637's
C<Koha::Patron::Image::Import> - see the Phase 2 spec's "Forward
compatibility" section.

=cut

sub _is_safe_relative_path {
    my ( $self, $path ) = @_;

    return 0 unless defined $path && length $path;
    return 0 if $path =~ /\0/;
    return 0 if $path =~ m{\A/};
    return 0 if $path =~ m{\A[A-Za-z]:[\\/]};

    for my $part ( split m{[\\/]+}, $path ) {
        next unless length $part;
        return 0 if $part eq '..';
    }

    return 1;
}

=head3 _check_photo_path_safe_and_exists

Validates that C<$filename> (as resolved relative to C<$extract_dir>)
cannot escape C<$extract_dir> - structurally via C<_is_safe_relative_path>,
then again via C<realpath> once the file is known to exist, to also catch
symlink-based escapes. Returns undef if safe, or an error code
(C<UNSAFE_PATH> or C<FILE_NOT_FOUND>) otherwise.

=cut

sub _check_photo_path_safe_and_exists {
    my ( $self, $extract_dir, $filename ) = @_;

    return 'UNSAFE_PATH' unless $self->_is_safe_relative_path($filename);

    my $candidate = File::Spec->catfile( $extract_dir, $filename );
    return 'FILE_NOT_FOUND' unless -f $candidate;

    my $real_dir  = realpath($extract_dir);
    my $real_file = realpath($candidate);
    return 'UNSAFE_PATH'
      unless defined $real_file
      && defined $real_dir
      && ( $real_file eq $real_dir || index( $real_file, "$real_dir/" ) == 0 );

    return;
}

=head3 _find_photo_image_files

Recursively collects every file under C<$dir> whose name matches
C<PHOTO_IMAGE_EXTENSION_RE>, returning each one's path relative to
C<$base>.

=cut

sub _find_photo_image_files {
    my ( $self, $dir, $base ) = @_;

    opendir( my $dh, $dir ) or return;
    my @entries = grep { !/^\.\.?$/ } readdir $dh;
    closedir $dh;

    my @found;
    for my $entry ( sort @entries ) {
        my $path = File::Spec->catfile( $dir, $entry );
        if ( -d $path ) {
            push @found, $self->_find_photo_image_files( $path, $base );
        }
        elsif ( $entry =~ PHOTO_IMAGE_EXTENSION_RE ) {
            push @found, File::Spec->abs2rel( $path, $base );
        }
    }
    return @found;
}

=head3 _find_photo_mapping_file

Recursively searches C<$dir> for a file named C<idlink.txt> or
C<datalink.txt> (case-insensitive), returning its full path, or undef if
none is found.

=cut

sub _find_photo_mapping_file {
    my ( $self, $dir ) = @_;

    opendir( my $dh, $dir ) or return;
    my @entries = readdir $dh;
    closedir $dh;

    for my $entry (@entries) {
        next if $entry =~ /^\.\.?$/;
        my $path = File::Spec->catfile( $dir, $entry );
        return $path if -f $path && $entry =~ /^(?:idlink|datalink)\.txt$/i;
        if ( -d $path ) {
            my $found = $self->_find_photo_mapping_file($path);
            return $found if $found;
        }
    }
    return;
}

=head3 _photo_rows_from_mapping_file

Parses C<$mapping_file> (tab- or comma-delimited "identifier,filename"
lines, delimiter sniffed per line) into a list of C<{ identifier,
filename }> hashrefs, or C<{ error => 'BAD_ROW' }> for a line that could
not be parsed.

=cut

sub _photo_rows_from_mapping_file {
    my ( $self, $mapping_file ) = @_;

    open my $fh, '<', $mapping_file or die "Unable to read $mapping_file: $!\n";
    my @lines = <$fh>;
    close $fh;

    my @rows;
    for my $line (@lines) {
        chomp $line;
        next unless length $line;

        my $delim = ( $line =~ /\t/ ) ? "\t" : ( $line =~ /,/ ) ? ',' : undef;
        unless ($delim) {
            push @rows, { error => 'BAD_ROW' };
            next;
        }

        my ( $identifier, $filename ) = split $delim, $line, 2;
        $identifier =~ s/[\"\r\n]//g if defined $identifier;
        $filename   =~ s/[\"\r\n]//g if defined $filename;

        unless ( defined $identifier && length $identifier && defined $filename && length $filename ) {
            push @rows, { error => 'BAD_ROW' };
            next;
        }

        push @rows, { identifier => $identifier, filename => $filename };
    }
    return @rows;
}

=head3 _photo_rows_from_filenames

Recursively finds every image file under C<$extract_dir> and returns a
C<{ identifier, filename }> hashref per file, where C<identifier> is the
file's own basename with its extension removed. Used when no mapping file
is present in the archive.

=cut

sub _photo_rows_from_filenames {
    my ( $self, $extract_dir ) = @_;

    my @rows;
    for my $relative ( $self->_find_photo_image_files( $extract_dir, $extract_dir ) ) {
        my ($basename) = $relative =~ m{([^/\\]+)$};
        ( my $stem = $basename ) =~ s/\.[^.]+$//;
        push @rows, { identifier => $stem, filename => $relative };
    }
    return @rows;
}

=head3 _import_photo_batch

Extracts the zip at C<$args-E<gt>{file}> (a local file path) and imports
every image it finds via C<_import_photo>: if the archive contains an
C<idlink.txt>/C<datalink.txt> mapping file, each row is resolved via that
mapping; otherwise every image file found is matched by its own filename's
stem against C<matchpoint> directly. Each row is processed in isolation -
one failure never aborts the rest of the batch. Rejects (without
extracting) an archive with more than C<PHOTO_MAX_ZIP_MEMBERS>
non-directory members. Symbolic-link members are skipped during
extraction - never followed, never created - since a symlink whose target
is an out-of-tree path, combined with a later member name that resolves
through it, would otherwise let a crafted zip write outside
C<$extract_dir> regardless of the per-name path checks. Returns
C<{ imported => [...], errors => [...] }>. Dies with a plain string only
if the zip itself cannot be read.

=cut

sub _import_photo_batch {
    my ( $self, $args ) = @_;
    my ( $zip_path, $matchpoint, $dry_run ) = @{$args}{qw( file matchpoint dry_run )};

    my $zip = Archive::Zip->new;
    die "Unable to read zip file: $zip_path\n"
      unless $zip->read($zip_path) == Archive::Zip::AZ_OK;

    my @non_dir_members = grep { !$_->isDirectory } $zip->members;
    if ( @non_dir_members > PHOTO_MAX_ZIP_MEMBERS ) {
        return { imported => [], errors => [ { error => 'TOO_MANY_MEMBERS' } ] };
    }

    my $extract_dir = tempdir( CLEANUP => 1 );
    for my $member ( $zip->members ) {
        next if $member->isDirectory;
        next if $member->isSymbolicLink;
        my $name = $member->fileName;
        next unless $self->_is_safe_relative_path($name);
        $member->extractToFileNamed( File::Spec->catfile( $extract_dir, $name ) ) == Archive::Zip::AZ_OK
          or die "Unable to extract $name from $zip_path\n";
    }

    my $result       = { imported => [], errors => [] };
    my $mapping_file = $self->_find_photo_mapping_file($extract_dir);
    my @rows =
      $mapping_file
      ? $self->_photo_rows_from_mapping_file($mapping_file)
      : $self->_photo_rows_from_filenames($extract_dir);

    for my $row (@rows) {
        my ( $identifier, $filename ) = @{$row}{qw( identifier filename )};

        if ( $row->{error} ) {
            push @{ $result->{errors} }, { identifier => $identifier, filename => $filename, error => $row->{error} };
            next;
        }

        my $path_error = $self->_check_photo_path_safe_and_exists( $extract_dir, $filename );
        if ($path_error) {
            push @{ $result->{errors} }, { identifier => $identifier, filename => $filename, error => $path_error };
            next;
        }

        my $real_file = realpath( File::Spec->catfile( $extract_dir, $filename ) );
        my $outcome   = eval {
            open my $fh, '<', $real_file or die "Unable to read $real_file: $!\n";
            my $r = $self->_import_photo(
                { file => $fh, identifier => $identifier, matchpoint => $matchpoint, dry_run => $dry_run } );
            close $fh;
            $r;
        };
        if ($@) {
            push @{ $result->{errors} }, { identifier => $identifier, filename => $filename, error => 'UNEXPECTED_ERROR' };
            next;
        }
        if ( $outcome->{error} ) {
            push @{ $result->{errors} }, { identifier => $identifier, filename => $filename, error => $outcome->{error} };
        }
        else {
            push @{ $result->{imported} }, { identifier => $identifier, filename => $filename };
        }
    }

    return $result;
}

=head3 _run_photo_job

Run a single C<type: photo> job: list the configured directory on the
job's file transport, and for every zip archive or loose image file
found (rejecting any listed filename containing a path separator, since
the listing comes from the transport and cannot be trusted), skip it via
per-(job, filename) content-hash dedup if unchanged since last import,
otherwise download and import it (a zip via C<_import_photo_batch>, a
loose file via C<_import_photo> keyed off its own filename stem), and
log a per-job run summary. Dedup history is only recorded for a file
that both actually ran for real (not C<dry_run>) and produced at least
one successful import - a dry run, or a file that fully failed, is left
eligible for retry on the next run rather than being permanently
skipped based on unchanged bytes.

=cut

sub _run_photo_job {
    my ( $self, $job ) = @_;

    my $debug   = $job->{debug}   || 0;
    my $verbose = $job->{verbose} || 0;

    my $transport_id = $job->{file_transport_id};
    unless ($transport_id) {
        say "JOB $job->{name} HAS NO file_transport_id, SKIPPING";
        return;
    }

    my $transport = Koha::File::Transports->find($transport_id);
    unless ($transport) {
        say "JOB $job->{name} REFERENCES UNKNOWN file_transport_id $transport_id, SKIPPING";
        return;
    }

    my $matchpoint = $job->{matchpoint};
    unless ($matchpoint) {
        say "JOB $job->{name} HAS NO matchpoint CONFIGURED, SKIPPING";
        return;
    }

    my $list_opts = $job->{path} ? { path => process_tt( $job->{path} ) } : {};
    my $files = try { $transport->list_files($list_opts) } catch { undef };
    unless ($files) {
        say "JOB $job->{name} UNABLE TO LIST FILES: "
          . join( '; ', map { $_->message } @{ $transport->object_messages } );
        return;
    }

    my $dry_run = $job->{parameters}->{dry_run};
    my $summary = { imported => 0, skipped => 0, errors => {} };

    foreach my $file (@$files) {
        my $filename = $file->{filename};
        next unless defined $filename;
        next unless $filename =~ /\.zip$/i || $filename =~ PHOTO_IMAGE_EXTENSION_RE;

        # The listing comes from the remote transport, which may be
        # compromised or malicious - never trust a path separator in a
        # listed filename, or it could be used to escape the download
        # tempdir (e.g. "../../../etc/cron.d/evil.png"), the same threat
        # _import_photo_batch's zip-slip guard defends against one layer
        # down, from the same untrusted source.
        if ( $filename =~ m{[/\\]} ) {
            say "JOB $job->{name} REJECTING UNSAFE FILENAME '$filename' FROM TRANSPORT LISTING";
            next;
        }

        my $directory  = tempdir( CLEANUP => 1 );
        my $local_path = "$directory/$filename";

        $debug && say "Downloading '$filename' via transport #$transport_id to '$local_path'";

        my $downloaded = try { $transport->download_file( $filename, $local_path, $list_opts ) } catch { 0 };
        unless ($downloaded) {
            say "JOB $job->{name} FAILED TO DOWNLOAD $filename: "
              . join( '; ', map { $_->message } @{ $transport->object_messages } );
            next;
        }

        my $content_hash = $self->_content_hash($local_path);
        unless ( $self->_job_should_run( $job->{name}, $content_hash, $filename ) ) {
            say "No changes since last run for $job->{name}:$filename, skipping" if $debug || $verbose;
            $summary->{skipped}++;
            next;
        }

        my $result;
        if ( $filename =~ /\.zip$/i ) {
            $result = eval {
                $self->_import_photo_batch( { file => $local_path, matchpoint => $matchpoint, dry_run => $dry_run } );
            };
            if ($@) {
                say "JOB $job->{name} FAILED TO PROCESS ZIP $filename: $@";
                next;
            }
        }
        else {
            my ($identifier) = $filename =~ /^(.+)\.[^.]+$/;
            my $outcome = eval {
                open my $fh, '<', $local_path or die "Unable to read $local_path: $!\n";
                my $r = $self->_import_photo(
                    { file => $fh, identifier => $identifier, matchpoint => $matchpoint, dry_run => $dry_run } );
                close $fh;
                $r;
            };
            if ($@) {
                say "JOB $job->{name} FAILED TO PROCESS $filename: $@";
                next;
            }
            $result =
              $outcome->{error}
              ? { imported => [], errors => [ { identifier => $identifier, filename => $filename, error => $outcome->{error} } ] }
              : { imported => [ { identifier => $identifier, filename => $filename } ], errors => [] };
        }

        $summary->{imported} += scalar @{ $result->{imported} };
        foreach my $error ( @{ $result->{errors} } ) {
            $summary->{errors}->{ $error->{error} }++;
            say "  error: $error->{error} (identifier="
              . ( $error->{identifier} // '' ) . ", filename=" . ( $error->{filename} // '' ) . ")"
              if $verbose;
        }

        my $imported_count = scalar @{ $result->{imported} };
        my $error_count    = scalar @{ $result->{errors} };

        # Don't record history for a dry run (there's nothing real to skip
        # next time), and don't record it for a file that fully failed
        # (zero imports, at least one error) - a file that never actually
        # imported anything should be retried next run, not permanently
        # dedup-skipped until its bytes happen to change. A partial
        # success (at least one import, even alongside some errors) still
        # records normally.
        unless ( $dry_run || ( $imported_count == 0 && $error_count > 0 ) ) {
            $self->_record_job_run(
                $job->{name}, $content_hash,
                { imported => $imported_count, errors => $error_count },
                $filename
            );
        }
    }

    if ($verbose) {
        say q{};
        say "Photo import complete for $job->{name}:";
        say "Imported: $summary->{imported}";
        say "Skipped:  $summary->{skipped}";
        say "Errors:   " . join( ', ', map { "$_=$summary->{errors}->{$_}" } sort keys %{ $summary->{errors} } );
        say q{};
    }
}

=head3 install

This is the 'install' method. Any database tables or other setup that should
be done when the plugin if first installed should be executed in this method.
The installation method should always return true if the installation succeeded
or false if it failed.

=cut

sub install() {
    my ( $self, $args ) = @_;

    return 1;
}

=head3 upgrade

This is the 'upgrade' method. It will be triggered when a newer version of a
plugin is installed over an existing older version of a plugin

=cut

sub upgrade {
    my ( $self, $args ) = @_;

    my $stored = $self->retrieve_data('configuration');
    return 1 unless $stored;

    my $jobs = eval { $self->get_configuration() };
    if ($@) {
        warn "PatronsImporterAdvanced: unable to read stored configuration during upgrade, "
          . "skipping transport migration: $@";
        return 1;
    }
    return 1 unless $jobs && ref $jobs eq 'ARRAY';

    my $before_yaml = _redacted_yaml($jobs);

    my $changed = 0;

    # Migrate every job's transport in a single transaction so a failure
    # partway through leaves neither orphan transport rows nor a config
    # that no longer matches the rows that were created.
    Koha::Database->new->schema->storage->txn_do(
        sub {
            foreach my $job (@$jobs) {
                next unless ref $job eq 'HASH';
                next unless $job->{sftp} || $job->{local} || $job->{file_transport};
                $self->_migrate_job_transport($job);
                $changed = 1;
            }
        }
    );

    if ($changed) {
        my $encrypted = Koha::Encryption->new->encrypt_hex( YAML::XS::Dump($jobs) );
        $self->store_data( { configuration => $encrypted } );
        logaction( "PatronsImporterAdvanced", "MigrateTransports", "", _redacted_yaml($jobs), "", $before_yaml );
    }

    return 1;
}

=head3 uninstall

This method will be run just before the plugin files are deleted
when a plugin is uninstalled. It is good practice to clean up
after ourselves!

=cut

sub uninstall {
    my ( $self, $args ) = @_;

    return 1;
}

sub delete_if_found {
    my ( $job, $output ) = @_;

    my $debug   = $job->{debug}   || 0;
    my $verbose = $job->{verbose} || 0;

    my $matchpoint = $job->{parameters}->{matchpoint};
    my $value      = $output->{$matchpoint};

    return unless $matchpoint && $value;

    my $patron =
      Koha::Patrons->find( { $matchpoint => $output->{$matchpoint} } );

    if ($patron) {
        say "MATCHING PATRON TO DELETE FOUND FOR "
          . "$matchpoint => $output->{$matchpoint}"
          if $verbose;
        $patron->move_to_deleted();
        $patron->delete();
    }
    else {
        say "NO MATCHING PATRON TO DELETE FOUND FOR "
          . "$matchpoint => $output->{$matchpoint}"
          if $verbose > 1;
    }
}

=head3 _content_hash

Return a SHA-256 hex digest of the given file's bytes.

=cut

sub _content_hash {
    my ( $self, $filepath ) = @_;

    open my $fh, '<:raw', $filepath or die "Cannot open $filepath: $!";
    local $/;
    my $content = <$fh>;
    close $fh;

    return sha256_hex($content);
}

=head3 _import_log

Return the stored per-job run history (a hashref keyed by job name), decoding
it from the plugin's C<import_log> data key. Defaults to an empty hashref.

=cut

sub _import_log {
    my ($self) = @_;

    my $stored = $self->retrieve_data('import_log');
    return {} unless $stored;

    my $data = eval { decode_json($stored) };
    return {} if $@;
    return $data // {};
}

=head3 _job_should_run

Given a job name and the content hash of its freshly downloaded input
file, return true if this content is new since the job's last recorded
run (i.e. the import should proceed), false if it's identical to last
time (skip). An optional C<$filename> keys the history on the
(job, filename) pair instead of the job name alone - used by photo jobs,
which process many files per run and need independent history per file;
record jobs (one file per job) omit it and keep the job-name-only key.

=cut

sub _job_should_run {
    my ( $self, $job_name, $content_hash, $filename ) = @_;

    my $key  = defined $filename ? "$job_name:$filename" : $job_name;
    my $log  = $self->_import_log;
    my $last = $log->{$key} or return 1;

    return ( $last->{last_hash} // '' ) ne $content_hash ? 1 : 0;
}

=head3 _record_job_run

Record that a job (optionally, one specific file within it - see
C<_job_should_run>) ran with the given content hash and result summary,
for future C<_job_should_run> comparisons.

=cut

sub _record_job_run {
    my ( $self, $job_name, $content_hash, $summary, $filename ) = @_;

    my $key = defined $filename ? "$job_name:$filename" : $job_name;
    my $log = $self->_import_log;
    $log->{$key} = {
        last_hash   => $content_hash,
        last_run_at => strftime( '%Y-%m-%dT%H:%M:%S', localtime ),
        %$summary,
    };

    $self->store_data( { import_log => encode_json($log) } );
}

1;
