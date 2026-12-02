#!/usr/bin/perl

# Koha::Plugin::FullText::ExtractJob : extraction des documents en attente et
# réindexation des notices liées. Extraction et indexation simulées.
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
use Test::More tests => 4;
use Test::MockModule;
use Test::MockObject;

use t::lib::Mocks;
use t::lib::TestBuilder;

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

# La tâche instancie Koha::Plugin::FullText : elle reçoit l'instance de test.
my $plugin_module = Test::MockModule->new('Koha::Plugin::FullText');
$plugin_module->mock( new => sub { $plugin } );

my %results = (
    ok    => { status => 'ok', text => 'Texte extrait' },
    vide  => { status => 'empty' },
    panne => { status => 'error', error => 'HTTP 503' },
);
my $extractor = Test::MockModule->new('Koha::Plugin::FullText::Extractor');
$extractor->mock( method => 'local' );
my $on_extract = sub { };
$extractor->mock(
    extract => sub {
        my ( undef, $doc ) = @_;
        $on_extract->($doc);
        my ($name) = $doc->{url} =~ m{/(\w+)$};
        return { %{ $results{$name} } };
    }
);

my @indexed;
my $indexer = Test::MockObject->new;
$indexer->mock( update_index  => sub { push @indexed, @{ $_[1] } } );
$indexer->mock( index_records => sub { } );                             # AddBiblio et ModBiblio
my $indexer_module = Test::MockModule->new('Koha::SearchEngine::Indexer');
$indexer_module->mock( new => sub { $indexer } );

sub new_job {
    return Koha::Plugin::FullText::ExtractJob->new(
        {
            status => 'new',
            type   => 'plugin_fulltext_extract',
            size   => 1,
            queue  => 'default',
            data   => '{}',
        }
    )->store;
}

sub status_of {
    my ($name) = @_;
    return $dbh->selectrow_array(
        "SELECT status FROM `$docs->{docs}` WHERE url = ?", undef,
        "https://example.org/$name"
    );
}

subtest 'process' => sub {
    plan tests => 9;
    $schema->storage->txn_begin;
    $dbh->do("DELETE FROM `$docs->{docs}`");
    @indexed = ();

    my $b1 = $builder->build_sample_biblio->biblionumber;
    my $b2 = $builder->build_sample_biblio->biblionumber;
    $docs->link_biblio( $b1, [ 'https://example.org/ok', 'https://example.org/vide' ] );
    $docs->link_biblio( $b2, ['https://example.org/panne'] );

    my $job = new_job();
    $job->process( {} );
    $job = Koha::BackgroundJobs->find( $job->id );

    is( $job->status, 'finished', 'job finished' );
    is_deeply(
        $job->report,
        { total => 3, ok => 1, empty => 1, error => 1, reindexed => 2, method => 'local' },
        'report'
    );
    my $messages = $job->decoded_data->{messages};
    is( scalar @$messages, 1, 'one message' );
    is_deeply(
        [ @{ $messages->[0] }{qw( code url error )} ], [ 'extraction', 'https://example.org/panne', 'HTTP 503' ],
        'extraction error reported with its URL'
    );
    is( status_of('ok'),    'ok',    'ok saved' );
    is( status_of('vide'),  'empty', 'empty saved' );
    is( status_of('panne'), 'error', 'error saved' );
    is_deeply( [ sort { $a <=> $b } @indexed ], [ sort { $a <=> $b } $b1, $b2 ], 'linked records reindexed' );
    is( $job->progress, 3, 'one step per document' );

    $schema->storage->txn_rollback;
};

subtest 'batches and reindexing errors' => sub {
    plan tests => 4;
    $schema->storage->txn_begin;
    $dbh->do("DELETE FROM `$docs->{docs}`");
    @indexed = ();
    local $Koha::Plugin::FullText::ExtractJob::BATCH_SIZE = 1;

    my $bn = $builder->build_sample_biblio->biblionumber;
    $docs->link_biblio( $bn, [ 'https://example.org/ok', 'https://example.org/vide' ] );

    my $calls = 0;
    $indexer->mock( update_index => sub { $calls++; die "Elasticsearch indisponible\n" if $calls == 1 } );

    my $job = new_job();
    $job->process( {} );
    $job = Koha::BackgroundJobs->find( $job->id );

    is( $calls,                    2, 'records reindexed after each batch' );
    is( $job->report->{reindexed}, 1, 'failed reindexing not counted' );
    my ($error) = grep { $_->{code} eq 'reindex' } @{ $job->decoded_data->{messages} };
    like( $error->{error} // '', qr/Elasticsearch indisponible/, 'reindexing error reported' );
    is( $job->report->{total}, 2, 'both documents extracted' );

    $indexer->mock( update_index => sub { push @indexed, @{ $_[1] } } );
    $schema->storage->txn_rollback;
};

subtest 'cancellation' => sub {
    plan tests => 2;
    $schema->storage->txn_begin;
    $dbh->do("DELETE FROM `$docs->{docs}`");
    local $Koha::Plugin::FullText::ExtractJob::BATCH_SIZE = 1;

    my $bn = $builder->build_sample_biblio->biblionumber;
    $docs->link_biblio( $bn, [ 'https://example.org/ok', 'https://example.org/vide' ] );

    my $job = new_job();
    $on_extract = sub { $dbh->do( "UPDATE background_jobs SET status = 'cancelled' WHERE id = ?", undef, $job->id ) };
    $job->process( {} );
    $on_extract = sub { };

    is( $docs->count_by_status('pending'),                       1, 'remaining document left pending' );
    is( Koha::BackgroundJobs->find( $job->id )->report->{total}, 1, 'stopped after the cancellation' );

    $schema->storage->txn_rollback;
};

END { Koha::Plugin::FullTextTest->cleanup if $plugin }
