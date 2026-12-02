#!/usr/bin/perl

# Installation, mise à jour et désinstallation du plugin (sous-classe de test).
# Pas de transaction : les tables sont créées et supprimées par du DDL.
# Les correspondances de Koha et Elasticsearch sont simulées.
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
use Test::More tests => 5;
use Test::MockModule;

use t::lib::Mocks;

use C4::Context;

use Koha::Plugin::FullTextTest;

my $dbh   = C4::Context->dbh;
my $class = 'Koha::Plugin::FullTextTest';
my $DOCS  = 'koha_plugin_fulltexttest_documents';

sub table_exists {
    my ($table) = @_;
    return $dbh->selectrow_array(
        'SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = DATABASE() AND table_name = ?',
        undef, $table
    ) ? 1 : 0;
}

sub data {
    my ($key) = @_;
    return $dbh->selectrow_array(
        'SELECT plugin_value FROM plugin_data WHERE plugin_class = ? AND plugin_key = ?',
        undef, $class, $key
    );
}

# Elasticsearch et les correspondances de Koha : appels notés, jamais exécutés.
my @calls;
my $plugin_module = Test::MockModule->new('Koha::Plugin::FullText');
my $kw_module     = Test::MockModule->new('Koha::Plugin::FullText::KeywordSearch');
my $es_module     = Test::MockModule->new('Koha::Plugin::FullText::Elasticsearch');
$kw_module->mock( sync           => sub { push @calls, [ sync => $_[1] ];  1 } );
$kw_module->mock( undeclare      => sub { push @calls, ['undeclare'];      1 } );
$es_module->mock( ensure_mapping => sub { push @calls, ['ensure_mapping']; 1 } );

t::lib::Mocks::mock_preference( 'SearchEngine', 'Zebra' );
$class->cleanup;

subtest 'install without Elasticsearch' => sub {
    plan tests => 5;
    @calls = ();
    ok( !table_exists($DOCS), 'no table before installation' );
    my $plugin = $class->instance;
    ok( table_exists($DOCS), 'tables created' );
    is( data('__INSTALLED__'),         1,                                'installed' );
    is( data('__INSTALLED_VERSION__'), $Koha::Plugin::FullText::VERSION, 'version stored' );
    is_deeply( \@calls, [], 'Elasticsearch and Koha mappings left alone' );
};

subtest 'upgrade' => sub {
    plan tests => 4;
    $plugin_module->mock( uses_elasticsearch => 1 );
    @calls = ();
    $dbh->do(
        'UPDATE plugin_data SET plugin_value = ? WHERE plugin_class = ? AND plugin_key = ?',
        undef, '1.0.0', $class, '__INSTALLED_VERSION__'
    );
    $dbh->do("DROP TABLE IF EXISTS koha_plugin_fulltexttest_biblio_documents");

    $class->instance;
    is( data('__INSTALLED_VERSION__'), $Koha::Plugin::FullText::VERSION, 'version updated' );
    ok( table_exists('koha_plugin_fulltexttest_biblio_documents'), 'missing table created again' );
    is_deeply( $calls[0], [ sync => { force => 1 } ], 'keyword declaration synchronized' );
    is_deeply( $calls[1], ['ensure_mapping'],         'Elasticsearch field checked' );
    $plugin_module->unmock('uses_elasticsearch');
};

subtest 'errors from Elasticsearch do not stop the installation' => sub {
    plan tests => 3;
    $class->cleanup;
    $plugin_module->mock( uses_elasticsearch => 1 );
    $kw_module->mock( sync           => sub { die "base occupée\n" } );
    $es_module->mock( ensure_mapping => sub { die "Elasticsearch absent\n" } );
    my $logger = Test::MockModule->new('Koha::Logger');
    my @logged;
    $logger->mock( warn => sub { push @logged, $_[1] } );

    $class->instance;
    is( data('__INSTALLED__'), 1, 'installed anyway' );
    like( $logged[0] // '', qr/base occupée/,         'mapping error logged' );
    like( $logged[1] // '', qr/Elasticsearch absent/, 'Elasticsearch error logged' );

    $plugin_module->unmock('uses_elasticsearch');
    $kw_module->mock( sync           => sub { push @calls, [ sync => $_[1] ];  1 } );
    $es_module->mock( ensure_mapping => sub { push @calls, ['ensure_mapping']; 1 } );
};

subtest 'uninstall' => sub {
    plan tests => 4;
    my $plugin = $class->instance;
    @calls = ();
    is( $plugin->uninstall, 1, 'uninstalled' );
    ok( !table_exists($DOCS), 'tables dropped' );
    is_deeply( \@calls, [ ['undeclare'] ], 'keyword declaration removed' );

    $class->instance;
    $kw_module->mock( undeclare => sub { die "erreur\n" } );
    my $logger = Test::MockModule->new('Koha::Logger');
    $logger->mock( warn => sub { } );
    is( $class->instance->uninstall, 1, 'uninstalled even if the declaration cannot be removed' );
};

END { $class->cleanup }
