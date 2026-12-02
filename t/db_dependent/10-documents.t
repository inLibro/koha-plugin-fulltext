#!/usr/bin/perl

# Koha::Plugin::FullText::Documents : cache des documents et liens avec les
# notices, dans les tables de la sous-classe de test.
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

use MARC::Field;

use t::lib::Mocks;
use t::lib::TestBuilder;

use C4::Biblio;
use C4::Context;
use Koha::Database;

use Koha::Plugin::FullTextTest;

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;
my $dbh     = C4::Context->dbh;

# Pas d'Elasticsearch : l'installation ne touche ni à l'index ni aux correspondances.
t::lib::Mocks::mock_preference( 'SearchEngine', 'Zebra' );

my $plugin = Koha::Plugin::FullTextTest->instance;    # DDL : avant toute transaction
my $docs   = $plugin->documents;
my ( $DOCS, $LINKS ) = @$docs{qw( docs links )};

sub doc_by_url {
    my ($url) = @_;
    return $dbh->selectrow_hashref( "SELECT * FROM `$DOCS` WHERE url = ?", undef, $url );
}

sub links_of {
    my ($biblionumber) = @_;
    return $dbh->selectcol_arrayref(
        "SELECT d.url FROM `$LINKS` l JOIN `$DOCS` d ON d.id = l.document_id WHERE l.biblionumber = ? ORDER BY d.url",
        undef, $biblionumber
    );
}

sub biblio_with_urls {
    my (@urls) = @_;
    my $biblio = $builder->build_sample_biblio;
    my $record = $biblio->metadata->record;
    $record->append_fields( MARC::Field->new( '856', '4', '0', map { ( u => $_ ) } @urls ) );
    C4::Biblio::ModBiblio( $record, $biblio->biblionumber, $biblio->frameworkcode );
    return $biblio;
}

subtest 'tables' => sub {
    plan tests => 3;
    is( $DOCS,  'koha_plugin_fulltexttest_documents',        'test documents table' );
    is( $LINKS, 'koha_plugin_fulltexttest_biblio_documents', 'test links table' );
    ok( eval { $dbh->do("SELECT 1 FROM `$DOCS` JOIN `$LINKS` LIMIT 0"); 1 }, 'tables created at installation' );
};

subtest 'url_hash and upload_hash_from_url' => sub {
    plan tests => 5;
    is( length $docs->url_hash('https://example.org/é'), 40, 'SHA-1 of the URL, wide characters included' );
    is( $docs->url_hash('https://a.org/1'),              $docs->url_hash('https://a.org/1'), 'stable' );
    is(
        $docs->upload_hash_from_url('https://opac.org/cgi-bin/koha/opac-retrieve-file.pl?id=abc123'), 'abc123',
        'Koha upload'
    );
    is(
        $docs->upload_hash_from_url('https://opac.org/cgi-bin/koha/opac-retrieve-file.pl?x=1&id=ABC#p'), 'ABC',
        'id after another parameter'
    );
    is( $docs->upload_hash_from_url('https://example.org/a.pdf'), undef, 'external URL' );
};

subtest 'link_biblio' => sub {
    plan tests => 12;
    $schema->storage->txn_begin;

    my $bn = $builder->build_sample_biblio->biblionumber;
    my ( $u1, $u2, $up ) = (
        'https://example.org/1.pdf', 'https://example.org/2.pdf',
        'https://opac.org/cgi-bin/koha/opac-retrieve-file.pl?id=f00d'
    );

    my $r = $docs->link_biblio( $bn, [ $u1, $u2, $u1 ] );
    is_deeply( $r,            { ready => [], new_pending => 1 }, 'unknown documents are pending' );
    is_deeply( links_of($bn), [ $u1, $u2 ],                      'one link per distinct URL' );
    is( doc_by_url($u1)->{status}, 'pending', 'document created as pending' );

    $docs->save_result( doc_by_url($u1)->{id}, { status => 'ok',    text  => 'Texte un' } );
    $docs->save_result( doc_by_url($u2)->{id}, { status => 'error', error => 'HTTP 404' } );
    $r = $docs->link_biblio( $bn, [ $u1, $u2 ] );
    is( $r->{new_pending}, 0, 'nothing pending any more' );
    is_deeply( [ map { $_->{text} } @{ $r->{ready} } ], ['Texte un'], 'only ok documents are ready' );

    my $other = $builder->build_sample_biblio->biblionumber;
    $r = $docs->link_biblio( $other, [$u1] );
    is_deeply(
        [ map { $_->{text} } @{ $r->{ready} } ], ['Texte un'],
        'document shared with another record, not refetched'
    );
    is( $docs->count_by_status, 2, 'no duplicate document' );

    $docs->link_biblio( $bn, [ $u2, $up ] );
    is_deeply( links_of($bn), [ $u2, $up ], 'links replaced' );
    ok( doc_by_url($u1), 'unlinked document kept for the other record' );
    is( doc_by_url($up)->{upload_hash}, 'f00d', 'upload hash stored' );

    $docs->link_biblio( $bn, [] );
    is_deeply( links_of($bn),    [],    'no URL: links removed' );
    is_deeply( links_of($other), [$u1], 'other record untouched' );

    $schema->storage->txn_rollback;
};

subtest 'counts, list and next_pending' => sub {
    plan tests => 9;
    $schema->storage->txn_begin;
    $dbh->do("DELETE FROM `$DOCS`");

    my $bn = $builder->build_sample_biblio->biblionumber;
    $docs->link_biblio( $bn, [ map { "https://example.org/$_" } 1 .. 5 ] );
    my @ids = map { doc_by_url("https://example.org/$_")->{id} } 1 .. 5;
    $docs->save_result( $ids[0], { status => 'ok', text => 'abc' } );
    $docs->save_result( $ids[1], { status => 'empty' } );
    $docs->save_result( $ids[2], { status => 'error', error => 'x' } );

    is_deeply(
        $docs->counts, { pending => 2, ok => 1, empty => 1, error => 1, total => 5 },
        'counts by status'
    );
    is( $docs->count_by_status('pending'), 2, 'count_by_status' );
    is( $docs->count_by_status,            5, 'count_by_status without status' );

    my $list = $docs->list( { page_size => 2 } );
    is( scalar @$list,       2,                              'page size' );
    is( $list->[0]{id},      ( sort { $b <=> $a } @ids )[0], 'newest first' );
    is( $list->[0]{biblios}, 1,                              'number of linked records' );
    is_deeply( [ map { $_->{id} } @{ $docs->list( { status => 'ok' } ) } ], [ $ids[0] ], 'filter by status' );
    is( scalar @{ $docs->list( { page_size => 2, page => 3 } ) }, 1, 'last page' );

    is_deeply(
        [ map { $_->{id} } @{ $docs->next_pending(1) } ], [ ( sort { $a <=> $b } @ids[ 3, 4 ] )[0] ],
        'oldest pending first, limited'
    );

    $schema->storage->txn_rollback;
};

subtest 'set_status, set_status_where and save_result' => sub {
    plan tests => 9;
    $schema->storage->txn_begin;
    $dbh->do("DELETE FROM `$DOCS`");

    my $bn = $builder->build_sample_biblio->biblionumber;
    $docs->link_biblio( $bn, [ 'https://example.org/a', 'https://example.org/b' ] );
    my ( $doc_a, $doc_b ) = map { doc_by_url("https://example.org/$_")->{id} } qw( a b );

    $docs->save_result(
        $doc_a,
        {
            status        => 'ok', text         => 'Échec', content_type => 'text/plain', etag => '"e"',
            last_modified => 'L',  content_sha1 => 'c' x 40
        }
    );
    my $row = doc_by_url('https://example.org/a');
    is( $row->{text},        'Échec', 'text stored as characters' );
    is( $row->{text_length}, 5,       'length in characters' );
    ok( $row->{extracted_on} && $row->{checked_on}, 'dates set' );
    is( $row->{etag}, '"e"', 'ETag stored' );

    $docs->save_result( $doc_b, { status => 'error', error => 'Fichier téléversé introuvable' } );
    is( doc_by_url('https://example.org/b')->{error}, 'Fichier téléversé introuvable', 'error stored' );

    $docs->set_status( $doc_b, 'pending' );
    $row = doc_by_url('https://example.org/b');
    is_deeply( [ @$row{qw( status error )} ], [ 'pending', undef ], 'set_status clears the error' );

    is( $docs->set_status_where( { status => 'error' }, 'pending' ), 0, 'no error to retry' );
    is( $docs->set_status_where( { status => 'ok' },    'pending' ), 1, 'one document changed' );
    is( $docs->set_status_where( {}, 'pending' ), 2, 'all documents' );

    $schema->storage->txn_rollback;
};

subtest 'due_for_recheck and touch_checked' => sub {
    plan tests => 4;
    $schema->storage->txn_begin;
    $dbh->do("DELETE FROM `$DOCS`");

    my $bn = $builder->build_sample_biblio->biblionumber;
    my ( $old, $new, $upload ) = (
        'https://example.org/vieux', 'https://example.org/recent',
        'https://opac.org/cgi-bin/koha/opac-retrieve-file.pl?id=abc'
    );
    $docs->link_biblio( $bn, [ $old, $new, $upload ] );
    $docs->save_result( doc_by_url($_)->{id}, { status => 'ok', text => 'x' } ) for $old, $new, $upload;
    $dbh->do( "UPDATE `$DOCS` SET checked_on = NOW() - INTERVAL 40 DAY WHERE url IN (?, ?)", undef, $old, $upload );

    is_deeply( [ map { $_->{url} } @{ $docs->due_for_recheck(30) } ], [$old], 'old external URL only' );
    is_deeply( $docs->due_for_recheck(0),                             [],     '0 days: never' );
    is( scalar @{ $docs->due_for_recheck('x') }, 1, 'invalid value: 30 days' );

    $docs->touch_checked( doc_by_url($old)->{id} );
    is_deeply( $docs->due_for_recheck(30), [], 'checked again' );

    $schema->storage->txn_rollback;
};

subtest 'biblionumbers_for and delete_orphans' => sub {
    plan tests => 5;
    $schema->storage->txn_begin;
    $dbh->do("DELETE FROM `$DOCS`");

    my $kept    = $builder->build_sample_biblio;
    my $deleted = $builder->build_sample_biblio;
    $docs->link_biblio( $kept->biblionumber,    ['https://example.org/commun'] );
    $docs->link_biblio( $deleted->biblionumber, [ 'https://example.org/commun', 'https://example.org/seul' ] );
    my ( $common, $alone ) = map { doc_by_url("https://example.org/$_")->{id} } qw( commun seul );

    is_deeply(
        [ sort { $a <=> $b } @{ $docs->biblionumbers_for($common) } ],
        [ sort { $a <=> $b } $kept->biblionumber, $deleted->biblionumber ], 'records of a document'
    );
    is_deeply( $docs->biblionumbers_for(), [], 'no document' );

    $dbh->do( "DELETE FROM biblio WHERE biblionumber = ?", undef, $deleted->biblionumber );
    $docs->delete_orphans;
    is_deeply( links_of( $deleted->biblionumber ), [], 'links of the deleted record removed' );
    ok( doc_by_url('https://example.org/commun'), 'shared document kept' );
    ok( !doc_by_url('https://example.org/seul'),  'orphan document removed' );

    $schema->storage->txn_rollback;
};

subtest 'scan_catalog' => sub {
    plan tests => 4;
    $schema->storage->txn_begin;

    my $biblio = biblio_with_urls( 'https://example.org/scan1.pdf', 'https://example.org/scan2.pdf', 'ftp://x.org/f' );
    cmp_ok( $docs->scan_catalog, '>=', 1, 'records scanned' );
    is_deeply(
        links_of( $biblio->biblionumber ),
        [ 'https://example.org/scan1.pdf', 'https://example.org/scan2.pdf' ],
        'every http(s) URL of the record linked'
    );

    $plugin->store_data( { url_tag => '85X' } );
    is( $docs->scan_catalog, 0, 'invalid tag: nothing scanned' );
    $plugin->store_data( { url_tag => '856', url_subfield => 'uu' } );
    is( $docs->scan_catalog, 0, 'invalid subfield: nothing scanned' );

    $schema->storage->txn_rollback;
};

subtest 'configuration defaults' => sub {
    plan tests => 3;
    $schema->storage->txn_begin;
    is( $plugin->conf('max_file_mb'), 50, 'default value' );
    $plugin->store_data( { max_file_mb => 7 } );
    is( $plugin->conf('max_file_mb'), 7, 'stored value' );
    $plugin->store_data( { max_file_mb => '' } );
    is( $plugin->conf('max_file_mb'), 50, 'empty value gives the default' );
    $schema->storage->txn_rollback;
};

END { Koha::Plugin::FullTextTest->cleanup if $plugin }
