#!/usr/bin/perl

# Route d'API GET /api/v1/contrib/fulltext/excerpts. Elasticsearch simulé.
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
use Test::Mojo;

use t::lib::Mocks;
use t::lib::TestBuilder;

use Koha::Database;
use Koha::Plugins;

use Koha::Plugin::FullTextTest;

my $schema  = Koha::Database->new->schema;
my $builder = t::lib::TestBuilder->new;

t::lib::Mocks::mock_preference( 'SearchEngine', 'Zebra' );
t::lib::Mocks::mock_config( 'enable_plugins', 1 );
my $plugin = Koha::Plugin::FullTextTest->instance;

# Seule l'instance de test fournit des routes ; le contrôleur la reçoit aussi.
my $plugins_module = Test::MockModule->new('Koha::Plugins');
$plugins_module->mock(
    GetPlugins => sub {
        my ( undef, $params ) = @_;
        return ( $params->{method} // '' ) eq 'api_namespace' ? ($plugin) : ();
    }
);
my $plugin_module = Test::MockModule->new('Koha::Plugin::FullText');
$plugin_module->mock( new => sub { $plugin } );

my ( @calls, $reply );
my $es_module = Test::MockModule->new('Koha::Plugin::FullText::Elasticsearch');
$es_module->mock(
    excerpts => sub {
        push @calls, $_[1];
        die $reply if !ref $reply;
        return $reply;
    }
);

my $t   = Test::Mojo->new('Koha::REST::V1');
my $url = '/api/v1/contrib/fulltext/excerpts';

subtest 'anonymous request' => sub {
    plan tests => 7;
    $schema->storage->txn_begin;
    @calls = ();
    $reply = { 1 => ["un \x{2}hockey\x{3} joué"] };

    $t->get_ok("$url?q=hockey&biblionumber=1&biblionumber=2")
        ->status_is(200)
        ->json_is( { excerpts => { 1 => ["un \x{2}hockey\x{3} joué"] } } );
    is( scalar @calls, 1, 'Elasticsearch queried once' );
    is_deeply( $calls[0]{biblionumbers}, [ 1, 2 ], 'biblionumbers' );
    is( $calls[0]{query}, 'hockey', 'query' );
    is( $calls[0]{opac},  1,        'OPAC rules (suppressed records hidden)' );

    $schema->storage->txn_rollback;
};

subtest 'query cleanup and limits' => sub {
    plan tests => 9;
    $schema->storage->txn_begin;
    @calls = ();
    $reply = {};

    $t->get_ok("$url?q=su,phr:hockey%20ti:arbitre%20kw:p%C3%A9nalit%C3%A9&biblionumber=1")->status_is(200);
    is( $calls[0]{query}, 'hockey arbitre pénalité', 'Koha index prefixes removed' );

    @calls = ();
    my $many = join '&', map { "biblionumber=$_" } 1 .. 150;
    $t->get_ok( "$url?q=" . ( 'a' x 1500 ) . "&$many" )->status_is(200);
    is( scalar @{ $calls[0]{biblionumbers} }, 100,  'at most 100 records' );
    is( length $calls[0]{query},              1000, 'query cut to 1000 characters' );

    $t->get_ok("$url?q=x&biblionumber=abc")->status_is(400);
    $schema->storage->txn_rollback;
};

subtest 'nothing to search' => sub {
    plan tests => 7;
    $schema->storage->txn_begin;
    @calls = ();

    $t->get_ok("$url?biblionumber=1")->status_is(200)->json_is( { excerpts => {} } );
    $t->get_ok("$url?q=hockey")->status_is(200)->json_is( { excerpts => {} } );
    is( scalar @calls, 0, 'Elasticsearch not queried' );

    $schema->storage->txn_rollback;
};

subtest 'excerpts disabled at the OPAC' => sub {
    plan tests => 4;
    $schema->storage->txn_begin;
    @calls = ();
    $plugin->store_data( { opac_excerpts => 0 } );

    $t->get_ok("$url?q=hockey&biblionumber=1")->status_is(200)->json_is( { excerpts => {} } );
    is( scalar @calls, 0, 'Elasticsearch not queried' );

    $schema->storage->txn_rollback;
};

subtest 'staff' => sub {
    plan tests => 8;
    $schema->storage->txn_begin;
    @calls = ();
    $reply = {};
    t::lib::Mocks::mock_preference( 'RESTBasicAuth', 1 );

    my $password = 'thePassword123';
    my $staff    = $builder->build_object( { class => 'Koha::Patrons', value => { flags => 2**2 } } );    # catalogue
    $staff->set_password( { password => $password, skip_validation => 1 } );
    my $userid = $staff->userid;

    $t->get_ok("//$userid:$password\@$url?q=hockey&biblionumber=1")->status_is(200);
    is( $calls[0]{opac}, 0, 'staff see suppressed records' );

    @calls = ();
    $plugin->store_data( { opac_excerpts => 0 } );
    $t->get_ok("//$userid:$password\@$url?q=hockey&biblionumber=1")->status_is(200);
    is( scalar @calls, 1, 'OPAC setting does not apply to staff' );

    $plugin->store_data( { intranet_excerpts => 0 } );
    @calls = ();
    $t->get_ok("//$userid:$password\@$url?q=hockey&biblionumber=1");
    is( scalar @calls, 0, 'staff excerpts disabled' );

    $schema->storage->txn_rollback;
};

subtest 'Elasticsearch error' => sub {
    plan tests => 4;
    $schema->storage->txn_begin;
    $reply = "délai dépassé\n";
    my $logger = Test::MockModule->new('Koha::Logger');
    my @logged;
    $logger->mock( warn => sub { push @logged, $_[1] } );

    $t->get_ok("$url?q=hockey&biblionumber=1")->status_is(500)->json_is( { error => 'Erreur Elasticsearch' } );
    like( $logged[0] // '', qr/délai dépassé/, 'error logged' );

    $schema->storage->txn_rollback;
};

END { Koha::Plugin::FullTextTest->cleanup if $plugin }
