#!/usr/bin/perl

# Koha::Plugin::FullText::KeywordSearch : modes et déclaration de full_text
# dans les correspondances de recherche de Koha (mode declared).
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
use Test::More tests => 7;
use Test::MockModule;

use t::lib::Mocks;

use Koha::Database;
use Koha::SearchEngine::Elasticsearch;
use Koha::SearchEngine::Elasticsearch::QueryBuilder;

use Koha::Plugin::FullTextTest;

my $schema = Koha::Database->new->schema;

t::lib::Mocks::mock_preference( 'SearchEngine', 'Zebra' );
my $plugin = Koha::Plugin::FullTextTest->instance;
my $kw     = $plugin->keyword;

my $kw_module = Test::MockModule->new('Koha::Plugin::FullText::KeywordSearch');

sub rs { $schema->resultset(shift) }

sub our_links {
    return rs('SearchMarcToField')->search(
        {
            'search_field.name'          => 'full_text',
            'search_marc_map.marc_field' => Koha::Plugin::FullText::KeywordSearch::DUMMY_MARC_FIELD,
            'search_marc_map.index_name' => 'biblios',
        },
        { join => [ 'search_field', 'search_marc_map' ] }
    );
}

# Part d'un état sans déclaration, quel que soit l'état de l'instance de test.
sub clean_start {
    $kw_module->mock( has_hook => 0 );
    $kw->undeclare;
    rs('SearchField')->search( { name => 'full_text' } )->delete;
}

subtest 'weight' => sub {
    plan tests => 5;
    $schema->storage->txn_begin;
    my %cases = ( '' => undef, '0' => undef, 'abc' => undef, '2.5' => 2.5, '3' => 3 );
    for my $value ( sort keys %cases ) {
        $plugin->store_data( { keyword_weight => $value } );
        is( $kw->weight, $cases{$value}, "weight '$value'" );
    }
    $schema->storage->txn_rollback;
};

subtest 'mode' => sub {
    plan tests => 4;
    $schema->storage->txn_begin;
    $kw_module->mock( has_hook => 1 );
    is( $kw->mode, 'hook', 'Koha has the hook' );
    $kw_module->mock( has_hook => 0 );
    is( $kw->mode, 'declared', 'Koha without the hook' );
    $plugin->store_data( { keyword_search => 0 } );
    is( $kw->mode, 'off', 'disabled' );
    is_deeply( $kw->search_fields( { index => 'biblios' } ), [], 'no field for the hook when disabled' );
    $kw_module->unmock('has_hook');
    $schema->storage->txn_rollback;
};

subtest 'declare' => sub {
    plan tests => 11;
    $schema->storage->txn_begin;
    clean_start();

    is( $kw->declare, 1, 'declared' );
    my $field = rs('SearchField')->find( { name => 'full_text' } );
    ok( $field, 'search field created' );
    is( $field->label,                         'Texte intégral', 'label stored as characters' );
    is( our_links->count,                      1,                'linked to the dummy MARC field' );
    is( our_links->next->get_column('search'), 1,                'searchable' );
    is_deeply( $kw->declaration, { field => 1, ours => 1, foreign => 0, search => 1 }, 'declaration' );

    is( $kw->declare, 0, 'nothing changed the second time' );

    $plugin->store_data( { keyword_weight => 4 } );
    is( $kw->declare,                                                   1, 'weight changed' );
    is( rs('SearchField')->find( { name => 'full_text' } )->weight + 0, 4, 'weight stored' );

    rs('SearchField')
        ->find( { name => 'full_text' } )
        ->update( { label => Koha::Plugin::FullText::KeywordSearch::LABEL_MOJIBAKE } );
    is( $kw->declare,                                              1, 'double-encoded label from 1.0.4 and earlier' );
    is( rs('SearchField')->find( { name => 'full_text' } )->label, 'Texte intégral', 'label repaired' );

    $schema->storage->txn_rollback;
};

subtest 'undeclare' => sub {
    plan tests => 6;
    $schema->storage->txn_begin;
    clean_start();

    is( $kw->undeclare, 0, 'nothing to remove' );

    $kw->declare;
    is( $kw->undeclare, 1, 'removed' );
    ok( !rs('SearchField')->find( { name => 'full_text' } ), 'field removed' );

    # Le champ a aussi une correspondance créée par quelqu'un d'autre.
    $kw->declare;
    my $field = rs('SearchField')->find( { name => 'full_text' } );
    my $map =
        rs('SearchMarcMap')->create( { index_name => 'biblios', marc_type => $kw->_marc_type, marc_field => '500a' } );
    rs('SearchMarcToField')
        ->create( { search_marc_map_id => $map->id, search_field_id => $field->id, filter => '', search => 1 } );
    is( $kw->declaration->{foreign}, 1, 'foreign mapping detected' );
    $kw->undeclare;
    ok( rs('SearchField')->find( { name => 'full_text' } ), 'field kept for the foreign mapping' );
    is( our_links->count, 0, 'only our link removed' );

    $schema->storage->txn_rollback;
};

subtest 'sync' => sub {
    plan tests => 5;
    $schema->storage->txn_begin;
    clean_start();

    is( $kw->sync( { force => 1 } ), 1, 'declared mode: declared' );
    is( $kw->sync,                   0, 'not checked again within SYNC_TTL' );

    rs('SearchField')->search( { name => 'full_text' } )->delete;    # « Réinitialiser les correspondances »
    is( $kw->sync( { force => 1 } ), 1, 'declared again after a reset' );

    $kw_module->mock( has_hook => 1 );
    is( $kw->sync( { force => 1 } ), 1, 'hook mode: declaration removed' );
    is( our_links->count,            0, 'no link left' );

    $kw_module->unmock('has_hook');
    $schema->storage->txn_rollback;
};

subtest 'Koha search fields' => sub {
    plan tests => 2;
    $schema->storage->txn_begin;
    clean_start();

    my $qb = Koha::SearchEngine::Elasticsearch::QueryBuilder->new( { index => 'biblios' } );
    Koha::SearchEngine::Elasticsearch->clear_search_fields_cache;
    ok( !( grep { /^full_text\b/ } @{ $qb->_search_fields } ), 'not searched before the declaration' );

    $kw->declare;
    ok( ( grep { /^full_text\b/ } @{ $qb->_search_fields } ), 'searched by keyword once declared' );

    $schema->storage->txn_rollback;
    Koha::SearchEngine::Elasticsearch->clear_search_fields_cache;
};

END { Koha::Plugin::FullTextTest->cleanup if $plugin }
