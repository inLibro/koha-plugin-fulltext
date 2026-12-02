#!/usr/bin/perl

# Chargement des modules, métadonnées et spécification d'API du plugin.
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

use Test::NoWarnings;
use Test::More tests => 5;

use File::Basename qw( dirname );
use File::Slurp    qw( read_file );
use JSON           qw( decode_json );

use Koha::Plugin::FullText;

my @modules = qw(
    Koha::Plugin::FullText
    Koha::Plugin::FullText::Controller
    Koha::Plugin::FullText::Documents
    Koha::Plugin::FullText::Elasticsearch
    Koha::Plugin::FullText::ExtractJob
    Koha::Plugin::FullText::Extractor
    Koha::Plugin::FullText::KeywordSearch
);

subtest 'modules' => sub {
    plan tests => scalar @modules;
    use_ok($_) for @modules;
};

subtest 'metadata' => sub {
    plan tests => 6;
    my $metadata = $Koha::Plugin::FullText::metadata;
    is( $metadata->{version}, $Koha::Plugin::FullText::VERSION, 'version is $VERSION' );
    like( $metadata->{version},         qr/^\d+\.\d+\.\d+$/,     'version is x.y.z' );
    like( $metadata->{minimum_version}, qr/^\d+\.\d+\.\d+$/,     'minimum_version is set' );
    like( $metadata->{date_updated},    qr/^\d{4}-\d{2}-\d{2}$/, 'date_updated is a date' );
    is( $metadata->{namespace}, 'fulltext', 'API namespace' );
    ok( $metadata->{name} && $metadata->{author} && $metadata->{description}, 'name, author and description' );
};

subtest 'configuration keys' => sub {
    plan tests => 2;
    my @keys = @Koha::Plugin::FullText::CONFIG_KEYS;
    is_deeply(
        [ sort grep { !exists $Koha::Plugin::FullText::DEFAULTS{$_} } @keys ], [],
        'every configuration key has a default'
    );
    is_deeply(
        [ sort keys %Koha::Plugin::FullText::DEFAULTS ], [ sort @keys ],
        'every default is a configuration key'
    );
};

subtest 'openapi.json' => sub {
    plan tests => 4;
    my $file = dirname(__FILE__) . '/../Koha/Plugin/FullText/api/openapi.json';
    my $spec = eval { decode_json( read_file( $file, binmode => ':raw' ) ) };
    ok( $spec, 'openapi.json is valid JSON' ) or diag $@;
    my $route = $spec->{'/excerpts'}{get} // {};
    is( $route->{'x-mojo-to'}, 'FullText::Controller#excerpts', 'route points to the controller' );
    my ($method) = ( $route->{'x-mojo-to'} // '' ) =~ /#(\w+)$/;
    ok( Koha::Plugin::FullText::Controller->can($method),     'controller method exists' );
    ok( $route->{responses}{200} && $route->{responses}{500}, '200 and 500 responses are described' );
};
