#!/usr/bin/perl

# Koha::Plugin::FullText::Elasticsearch avec un client Elasticsearch simulé :
# découpage du texte, définition du champ, correspondances, extraits.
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

use Test::NoWarnings;
use Test::More tests => 8;
use Test::Exception;
use Test::MockModule;
use Test::MockObject;

use JSON         qw( decode_json );
use MIME::Base64 qw( decode_base64 );

use t::lib::Mocks;

use Koha::Plugin::FullText::Elasticsearch;

my $CHUNK = Koha::Plugin::FullText::Elasticsearch::CHUNK_CHARS;
my %conf;
my $plugin = Test::MockObject->new;
$plugin->mock( conf => sub { $conf{ $_[1] } } );

# Client simulé : chaque appel est noté dans @calls ; %reply donne les réponses.
my ( @calls, %reply );
my $client = Test::MockObject->new;
for my $api (qw( indices ingest nodes )) {
    my $sub = Test::MockObject->new;
    for my $method (qw( get_field_mapping get_settings put_mapping put_settings simulate info )) {
        $sub->mock(
            $method => sub {
                my ( undef, %args ) = @_;
                push @calls, [ "$api.$method", \%args ];
                my $r = $reply{"$api.$method"};
                return ref $r eq 'CODE' ? $r->(%args) : $r;
            }
        );
    }
    $client->mock( $api => sub { $sub } );
}
$client->mock(
    search => sub {
        my ( undef, %args ) = @_;
        push @calls, [ 'search', \%args ];
        return $reply{search};
    }
);

my $es_module = Test::MockModule->new('Koha::Plugin::FullText::Elasticsearch');
$es_module->mock( client     => sub { $client } );
$es_module->mock( index_name => sub { 'koha_test_biblios' } );

sub es {
    %conf                                                   = @_;
    @calls                                                  = ();
    %Koha::Plugin::FullText::Elasticsearch::mapping_checked = ();
    return bless { plugin => $plugin }, 'Koha::Plugin::FullText::Elasticsearch';
}

sub field_mapping {
    my ($mapping) = @_;
    return {} unless $mapping;
    return { koha_test_biblios => { mappings => { full_text => { mapping => { full_text => $mapping } } } } };
}

sub settings {
    my ($max) = @_;
    return {
        koha_test_biblios => { settings => { defined $max ? ( 'index.highlight.max_analyzed_offset' => $max ) : () } }
    };
}

subtest 'chunk_text' => sub {
    plan tests => 8;
    my $c = sub { Koha::Plugin::FullText::Elasticsearch->chunk_text(@_) };
    is_deeply( [ $c->(undef) ],   [],        'undef' );
    is_deeply( [ $c->('') ],      [],        'empty' );
    is_deeply( [ $c->('court') ], ['court'], 'short text is one chunk' );
    my $exact = 'x' x $CHUNK;
    is_deeply( [ $c->($exact) ], [$exact], 'exactly CHUNK_CHARS is one chunk' );

    my $words  = join ' ', map { "mot$_" } 1 .. 5000;
    my @chunks = $c->($words);
    ok( @chunks > 1,                           'long text is cut' );
    ok( !( grep { length > $CHUNK } @chunks ), 'no chunk is longer than CHUNK_CHARS' );
    is( join( ' ', @chunks ), $words, 'chunks are cut on spaces and nothing is lost' );

    my $nospace = 'é' x ( $CHUNK * 2 + 10 );
    is_deeply( [ map { length } $c->($nospace) ], [ $CHUNK, $CHUNK, 10 ], 'text without spaces is cut hard' );
};

subtest 'limits and field definition' => sub {
    plan tests => 4;
    is( es()->max_chars,                    1_000_000, 'default max_chars' );
    is( es( max_chars => 5000 )->max_chars, 5000,      'configured max_chars' );
    cmp_ok( es( max_chars => 5_000_000 )->highlight_max, '>', 5_000_000, 'highlight limit is above max_chars' );
    is_deeply(
        Koha::Plugin::FullText::Elasticsearch->field_definition,
        { type => 'text', analyzer => 'analyzer_standard', search_analyzer => 'analyzer_standard' },
        'text field with the Koha analyzer, no subfields'
    );
};

subtest 'mapping_status' => sub {
    plan tests => 8;
    %reply = ( 'indices.get_field_mapping' => field_mapping(), 'indices.get_settings' => settings() );
    my $s = es()->mapping_status;
    is( $s->{exists},        0,         'missing field' );
    is( $s->{highlight_max}, 1_000_000, 'Elasticsearch default highlight limit' );

    %reply = (
        'indices.get_field_mapping' => field_mapping( { type => 'text', analyzer => 'analyzer_standard' } ),
        'indices.get_settings'      => settings(2_000_000),
    );
    $s = es( max_chars => 1000 )->mapping_status;
    is_deeply( [ @$s{qw( exists ok subfields highlight_ok )} ], [ 1, 1, [], 1 ], 'correct field' );

    %reply =
        ( 'indices.get_field_mapping' => field_mapping( { type => 'text' } ), 'indices.get_settings' => settings() );
    $s = es()->mapping_status;
    is( $s->{analyzer}, 'standard', 'default analyzer' );
    is( $s->{ok},       0,          'wrong analyzer is not ok' );

    %reply = (
        'indices.get_field_mapping' => field_mapping(
            {
                type   => 'text', analyzer => 'analyzer_standard',
                fields => {
                    raw    => { type => 'keyword', ignore_above => 256 },
                    ci_raw => { type => 'keyword' },
                    phrase => { type => 'text' },
                }
            }
        ),
        'indices.get_settings' => settings(10),
    );
    $s = es()->mapping_status;
    is_deeply( $s->{subfields},         [qw( ci_raw phrase raw )], 'subfields added by Koha' );
    is_deeply( $s->{keyword_subfields}, { raw => 1, ci_raw => 0 }, 'ignore_above per keyword subfield' );
    is( $s->{highlight_ok}, 0, 'highlight limit too low' );
};

subtest 'ensure_mapping' => sub {
    plan tests => 8;

    %reply = ( 'indices.get_field_mapping' => field_mapping(), 'indices.get_settings' => settings() );
    my $es = es( max_chars => 1000 );
    ok( $es->ensure_mapping, 'missing field' );
    my ($put) = grep { $_->[0] eq 'indices.put_mapping' } @calls;
    is_deeply(
        $put->[1]{body}{properties}{full_text}, Koha::Plugin::FullText::Elasticsearch->field_definition,
        'field created with the plugin definition'
    );
    ok( !( grep { $_->[0] eq 'indices.put_settings' } @calls ), 'default highlight limit is enough for 1000 chars' );

    @calls = ();
    $es->ensure_mapping;
    is( scalar @calls, 0, 'not checked again within MAPPING_CHECK_TTL' );

    %reply =
        ( 'indices.get_field_mapping' => field_mapping( { type => 'keyword' } ), 'indices.get_settings' => settings() );
    throws_ok { es()->ensure_mapping } qr/mauvaise définition.*rebuild_elasticsearch\.pl -d -b/,
        'wrong definition dies';

    %reply = (
        'indices.get_field_mapping' => field_mapping(
            { type => 'text', analyzer => 'analyzer_standard', fields => { raw => { type => 'keyword' } } }
        ),
        'indices.get_settings' => settings(),
    );
    es( max_chars => 5_000_000 )->ensure_mapping;
    ($put) = grep { $_->[0] eq 'indices.put_mapping' } @calls;
    is( $put->[1]{body}{properties}{full_text}{fields}{raw}{ignore_above}, 256, 'ignore_above set on raw' );
    my ($settings) = grep { $_->[0] eq 'indices.put_settings' } @calls;
    ok( $settings, 'highlight limit raised' );
    cmp_ok( $settings->[1]{body}{index}{highlight}{max_analyzed_offset}, '>', 5_000_000, 'above max_chars' );
};

subtest 'has_attachment_processor' => sub {
    plan tests => 2;
    %reply = ( 'nodes.info' =>
            { nodes => { n1 => { ingest => { processors => [ { type => 'set' }, { type => 'attachment' } ] } } } } );
    is( es()->has_attachment_processor, 1, 'attachment found' );
    %reply = ( 'nodes.info' => { nodes => { n1 => { ingest => { processors => [ { type => 'set' } ] } } } } );
    is( es()->has_attachment_processor, 0, 'attachment missing' );
};

subtest 'extract_attachment' => sub {
    plan tests => 4;
    %reply = (
        'ingest.simulate' => {
            docs => [
                { doc => { _source => { attachment => { content => 'Texte', content_type => 'application/pdf' } } } }
            ]
        }
    );
    my $es = es( max_chars => 1234 );
    is_deeply( [ $es->extract_attachment('octets') ], [ 'Texte', 'application/pdf' ], 'text and type' );
    my $body = $calls[0][1]{body};
    is( decode_base64( $body->{docs}[0]{_source}{data} ),            'octets', 'document sent in base64' );
    is( $body->{pipeline}{processors}[0]{attachment}{indexed_chars}, 1234,     'indexed_chars is max_chars' );

    %reply = ( 'ingest.simulate' => { docs => [ { error => { type => 'x', reason => 'document chiffré' } } ] } );
    throws_ok { es()->extract_attachment('x') } qr/attachment : document chiffré/, 'Elasticsearch error';
};

subtest 'excerpts' => sub {
    plan tests => 7;
    is_deeply( es()->excerpts( { query => 'x' } ),                      {}, 'no biblionumber' );
    is_deeply( es()->excerpts( { query => '', biblionumbers => [1] } ), {}, 'empty query' );
    is( scalar @calls, 0, 'Elasticsearch not called' );

    %reply = (
        search => {
            hits =>
                { hits => [ { _id => '2', highlight => { full_text => ["a \x{2}hockey\x{3} b"] } }, { _id => '3' } ] }
        }
    );
    t::lib::Mocks::mock_preference( 'OpacSuppression', 1 );
    my $es = es();
    is_deeply(
        $es->excerpts( { query => 'hockey', biblionumbers => [ 2, 3 ], opac => 1 } ),
        { 2 => ["a \x{2}hockey\x{3} b"] },
        'fragments by biblionumber, hits without highlight left out'
    );
    my $query = $calls[0][1]{body}{query}{bool};
    is_deeply( $query->{filter}[0], { ids => { values => [ '2', '3' ] } }, 'limited to the given biblionumbers' );
    ok( ( grep { $_->{bool}{must_not} } @{ $query->{filter} } ), 'suppressed records excluded at the OPAC' );

    @calls = ();
    $es->excerpts( { query => 'hockey', biblionumbers => [2], opac => 0 } );
    is( scalar @{ $calls[0][1]{body}{query}{bool}{filter} }, 1, 'no suppression filter for staff' );
};
