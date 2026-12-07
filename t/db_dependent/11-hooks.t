#!/usr/bin/perl

# Hooks du plugin (indexation, recherche par mot-clé, tâche nocturne) et mise
# en file de l'extraction. Elasticsearch est simulé.
#
# This program is free software; you can redistribute it and/or modify it
# under the terms of the GNU General Public License as published by the Free
# Software Foundation; either version 3 of the License, or (at your option) any
# later version.
#
# This program is distributed in the hope that it will be useful, but WITHOUT
# ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS
# FOR A PARTICULAR PURPOSE. See the GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License along with
# this program; if not, see <https://www.gnu.org/licenses>.

use Modern::Perl;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../..", "$FindBin::Bin/../lib";

use Test::NoWarnings;
use Test::More tests => 10;
use Test::MockModule;

use CGI;
use MARC::Field;

use t::lib::Mocks;
use t::lib::TestBuilder;

use C4::Biblio;
use C4::Context;
use Koha::BackgroundJobs;
use Koha::Database;

use Koha::Plugin::FullText::ExtractJob;
use Koha::Plugin::FullTextTest;

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;
my $dbh     = C4::Context->dbh;

t::lib::Mocks::mock_preference( 'SearchEngine', 'Zebra' );

my $plugin = Koha::Plugin::FullTextTest->instance;
my $docs   = $plugin->documents;
my $CHUNK  = Koha::Plugin::FullText::Elasticsearch::CHUNK_CHARS;

my $plugin_module = Test::MockModule->new('Koha::Plugin::FullText');
my $scheduled     = 0;

sub record_with_urls {
    my ( $tag, $code, @urls ) = @_;
    my $biblio = $builder->build_sample_biblio;
    my $record = $biblio->metadata->record;
    $record->append_fields( MARC::Field->new( $tag, '4', '0', map { ( $code => $_ ) } @urls ) ) if @urls;
    return ( $biblio, $record );
}

subtest 'urls_from_record and biblionumber_from_record' => sub {
    plan tests => 4;
    $schema->storage->txn_begin;

    my ( $biblio, $record ) = record_with_urls(
        '856', 'u', ' https://example.org/a.pdf ', 'ftp://example.org/b', 'https://example.org/a.pdf',
        'HTTP://EXAMPLE.ORG/C'
    );
    is_deeply(
        [ $plugin->urls_from_record($record) ],
        [ 'https://example.org/a.pdf', 'HTTP://EXAMPLE.ORG/C' ],
        'trimmed, http(s) only, no duplicates'
    );
    is( $plugin->biblionumber_from_record($record), $biblio->biblionumber, 'biblionumber read from the record' );

    $plugin->store_data( { url_tag => '956', url_subfield => 'x' } );
    ( undef, $record ) = record_with_urls( '956', 'x', 'https://example.org/autre' );
    is_deeply( [ $plugin->urls_from_record($record) ], ['https://example.org/autre'], 'configured field' );

    is( $plugin->biblionumber_from_record( MARC::Record->new ), undef, 'record without biblionumber' );

    $schema->storage->txn_rollback;
};

subtest 'elasticsearch_to_document' => sub {
    plan tests => 9;
    $schema->storage->txn_begin;

    $scheduled = 0;
    $plugin_module->mock( schedule_extraction => sub { $scheduled++ } );

    my ( $biblio, $record ) =
        record_with_urls( '856', 'u', 'https://example.org/long.pdf', 'https://example.org/court.txt' );

    my %document = ( title => ['x'] );
    $plugin->elasticsearch_to_document( { index => 'authorities', record => $record, document => \%document } );
    is_deeply( \%document, { title => ['x'] }, 'authorities are ignored' );

    %document = ( title => ['x'], full_text => ['valeur de 999$Z'] );
    $plugin->elasticsearch_to_document( { index => 'biblios', record => $record, document => \%document } );
    ok( !exists $document{full_text}, 'nothing extracted yet: value removed' );
    is( $scheduled, 1, 'extraction scheduled' );

    my $long = join ' ', ('hockey') x ( $CHUNK / 3 );
    my $doc  = $dbh->selectrow_hashref(
        "SELECT id FROM `$docs->{docs}` WHERE url = ?", undef,
        'https://example.org/long.pdf'
    );
    $docs->save_result( $doc->{id}, { status => 'ok', text => $long } );
    $doc = $dbh->selectrow_hashref(
        "SELECT id FROM `$docs->{docs}` WHERE url = ?", undef,
        'https://example.org/court.txt'
    );
    $docs->save_result( $doc->{id}, { status => 'ok', text => 'Pénalité mineure' } );

    $scheduled = 0;
    %document  = ();
    $plugin->elasticsearch_to_document( { index => 'biblios', record => $record, document => \%document } );
    is( $scheduled, 0, 'nothing pending: no extraction scheduled' );
    my @values = @{ $document{full_text} // [] };
    ok( @values > 2,                           'long text sent in chunks' );
    ok( !( grep { length > $CHUNK } @values ), 'every chunk within CHUNK_CHARS' );
    my $joined = join ' ', @values;
    ok( $joined eq "$long Pénalité mineure" || $joined eq "Pénalité mineure $long", 'all the text of both documents' );

    my $logger = Test::MockModule->new('Koha::Logger');
    my @logged;
    $logger->mock( warn => sub { push @logged, $_[1] } );
    my $documents = Test::MockModule->new('Koha::Plugin::FullText::Documents');
    $documents->mock( link_biblio => sub { die "base indisponible\n" } );
    %document = ( title => ['x'] );
    $plugin->elasticsearch_to_document( { index => 'biblios', record => $record, document => \%document } );
    is_deeply( \%document, { title => ['x'] }, 'an error never stops the indexing' );
    like( $logged[0] // '', qr/base indisponible/, 'error logged' );

    $plugin_module->unmock('schedule_extraction');
    $schema->storage->txn_rollback;
};

subtest 'before_index_action' => sub {
    plan tests => 3;
    my @calls;
    $plugin_module->mock( _ensure_mapping_quietly => sub { push @calls, 'mapping' } );
    $plugin_module->mock( _sync_keyword_quietly   => sub { push @calls, 'keyword' } );

    $plugin->before_index_action( { payload => { engine => 'Zebra',         index => 'biblios' } } );
    $plugin->before_index_action( { payload => { engine => 'Elasticsearch', index => 'authorities' } } );
    is_deeply( \@calls, [], 'Zebra and authorities ignored' );

    $plugin->before_index_action( { payload => { engine => 'Elasticsearch', index => 'biblios' } } );
    is_deeply( \@calls, [ 'keyword', 'mapping' ], 'keyword declaration and mapping checked' );

    @calls = ();
    $plugin->before_index_action( {} );
    is_deeply( \@calls, [], 'no payload' );

    $plugin_module->unmock('_ensure_mapping_quietly');
    $plugin_module->unmock('_sync_keyword_quietly');
};

subtest 'elasticsearch_search_fields' => sub {
    plan tests => 5;
    $schema->storage->txn_begin;

    is_deeply( $plugin->elasticsearch_search_fields( { index => 'biblios' } ), [], 'Zebra: nothing' );

    $plugin_module->mock( uses_elasticsearch => 1 );
    my $keyword = Test::MockModule->new('Koha::Plugin::FullText::KeywordSearch');
    $keyword->mock( has_hook => 1 );

    is_deeply( $plugin->elasticsearch_search_fields( { index => 'biblios' } ),     [ ['full_text'] ], 'hook mode' );
    is_deeply( $plugin->elasticsearch_search_fields( { index => 'authorities' } ), [], 'authorities: nothing' );
    $plugin->store_data( { keyword_weight => '3' } );
    is_deeply( $plugin->elasticsearch_search_fields( { index => 'biblios' } ), [ [ 'full_text', 3 ] ], 'with weight' );

    $keyword->mock( has_hook => 0 );
    is_deeply(
        $plugin->elasticsearch_search_fields( { index => 'biblios' } ), [],
        'declared mode: Koha reads the field from its mappings, not from the hook'
    );

    $plugin_module->unmock('uses_elasticsearch');
    $schema->storage->txn_rollback;
};

subtest 'schedule_extraction' => sub {
    plan tests => 4;
    $schema->storage->txn_begin;
    Koha::BackgroundJobs->search( { type => $plugin->job_type } )->delete;

    my @enqueued;
    my $job_module = Test::MockModule->new('Koha::Plugin::FullText::ExtractJob');
    $job_module->mock( enqueue => sub { push @enqueued, $_[1]; return 4242 } );

    $docs->link_biblio(
        $builder->build_sample_biblio->biblionumber,
        [ 'https://example.org/1', 'https://example.org/2' ]
    );
    is( $plugin->schedule_extraction, 4242, 'new job' );
    is( $enqueued[0]{job_size},       2,    'job size is the number of pending documents' );

    my $waiting = $builder->build_object(
        { class => 'Koha::BackgroundJobs', value => { type => $plugin->job_type, status => 'new' } } );
    @enqueued = ();
    is( $plugin->schedule_extraction, $waiting->id, 'waiting job reused' );
    is( scalar @enqueued,             0,            'nothing enqueued' );

    $schema->storage->txn_rollback;
};

subtest 'cronjob_nightly' => sub {
    plan tests => 6;
    $schema->storage->txn_begin;
    $dbh->do("DELETE FROM `$docs->{docs}`");

    my $bn = $builder->build_sample_biblio->biblionumber;
    $docs->link_biblio( $bn, [ map { "https://example.org/$_" } qw( erreur change pareil ) ] );
    my %id = map {
        $_ => $dbh->selectrow_array( "SELECT id FROM `$docs->{docs}` WHERE url = ?", undef, "https://example.org/$_" )
    } qw( erreur change pareil );
    $docs->save_result( $id{erreur}, { status => 'error', error => 'HTTP 500' } );
    $docs->save_result( $id{$_},     { status => 'ok',    text  => 'x' } ) for qw( change pareil );
    $dbh->do("UPDATE `$docs->{docs}` SET checked_on = NOW() - INTERVAL 60 DAY");

    my $orphan = $builder->build_sample_biblio->biblionumber;
    $docs->link_biblio( $orphan, ['https://example.org/orphelin'] );
    $dbh->do( 'DELETE FROM biblio WHERE biblionumber = ?', undef, $orphan );

    $scheduled = 0;
    $plugin_module->mock( schedule_extraction   => sub { $scheduled++ } );
    $plugin_module->mock( _sync_keyword_quietly => sub { } );

    $plugin->cronjob_nightly;
    is( $docs->count_by_status, 4, 'Zebra: nothing done' );

    $plugin_module->mock( uses_elasticsearch => 1 );
    my $extractor = Test::MockModule->new('Koha::Plugin::FullText::Extractor');
    $extractor->mock( has_changed => sub { $_[1]{url} =~ /change/ ? 1 : 0 } );

    $plugin->cronjob_nightly;
    my $status = $dbh->selectall_hashref(
        "SELECT url, status, checked_on > NOW() - INTERVAL 1 DAY AS fresh FROM `$docs->{docs}`", 'url' );
    ok( !$status->{'https://example.org/orphelin'}, 'orphan removed' );
    is( $status->{'https://example.org/erreur'}{status}, 'pending', 'error retried' );
    is( $status->{'https://example.org/change'}{status}, 'pending', 'changed document extracted again' );
    is_deeply(
        [ @{ $status->{'https://example.org/pareil'} }{qw( status fresh )} ], [ 'ok', 1 ],
        'unchanged document checked'
    );
    is( $scheduled, 1, 'extraction scheduled' );

    $plugin_module->unmock($_) for qw( schedule_extraction _sync_keyword_quietly uses_elasticsearch );
    $schema->storage->txn_rollback;
};

subtest 'cronjob_nightly without retry' => sub {
    plan tests => 1;
    $schema->storage->txn_begin;
    $dbh->do("DELETE FROM `$docs->{docs}`");
    $plugin->store_data( { retry_errors => 0 } );
    my $bn = $builder->build_sample_biblio->biblionumber;
    $docs->link_biblio( $bn, ['https://example.org/erreur'] );
    $dbh->do("UPDATE `$docs->{docs}` SET status = 'error'");

    $plugin_module->mock( uses_elasticsearch    => 1 );
    $plugin_module->mock( _sync_keyword_quietly => sub { } );
    $plugin->cronjob_nightly;
    is( $docs->count_by_status('error'), 1, 'errors left alone' );

    $plugin_module->unmock($_) for qw( _sync_keyword_quietly uses_elasticsearch );
    $schema->storage->txn_rollback;
};

subtest 'status without Elasticsearch' => sub {
    plan tests => 2;
    my $status = $plugin->status;
    is( $status->{search_engine}, 'Zebra', 'search engine' );
    ok( !exists $status->{mapping}, 'Elasticsearch not queried' );
};

subtest 'new does not read the request' => sub {
    plan tests => 4;

    # Koha instancie le plugin pour chaque hook : new ne doit pas lire le
    # corps d'une requête POST destinée à la page ou à un autre plugin.
    my $body = 'op=cud-autre&valeur=42';
    local $ENV{REQUEST_METHOD} = 'POST';
    local $ENV{CONTENT_TYPE}   = 'application/x-www-form-urlencoded';
    local $ENV{CONTENT_LENGTH} = length $body;
    open my $stdin, '<', \$body or die $!;
    local *STDIN = $stdin;

    my $instance = Koha::Plugin::FullTextTest->new( { enable_plugins => 1 } );
    ok( !exists $instance->{cgi}, 'no CGI object created by new' );
    is( tell(STDIN), 0, 'request body left unread' );

    my $cgi = CGI->new;
    is( $cgi->param('valeur'), 42, 'the page still gets its parameters' );

    my $given = Koha::Plugin::FullTextTest->new( { enable_plugins => 1, cgi => $cgi } );
    is( $given->cgi, $cgi, 'the CGI object given by Koha is used' );
};

END { Koha::Plugin::FullTextTest->cleanup if $plugin }
