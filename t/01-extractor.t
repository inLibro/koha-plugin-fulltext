#!/usr/bin/perl

# Koha::Plugin::FullText::Extractor : téléchargement simulé et conversion en
# texte. Aucun accès à la base, à Elasticsearch ni au réseau.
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
use Test::More tests => 11;
use Test::Exception;
use Test::MockModule;
use Test::MockObject;

use Digest::SHA qw( sha1_hex );
use Encode      qw( encode );
use HTTP::Response;

use Koha::Plugin::FullText;
use Koha::Plugin::FullText::Extractor;

# Plugin simulé : configuration en mémoire et Elasticsearch simulé.
my %conf;
my $es = Test::MockObject->new;
$es->mock( max_chars                => sub { $conf{max_chars} // 1_000_000 } );
$es->mock( has_attachment_processor => sub { $conf{_has_attachment} } );
$es->mock( extract_attachment => sub { return ( "texte ES de " . length( $_[1] ) . " octets", 'application/pdf' ) } );
my $plugin = Test::MockObject->new;
$plugin->mock( conf => sub { $conf{ $_[1] } } );
$plugin->mock( es   => sub { $es } );

sub extractor {
    %conf = @_;
    return Koha::Plugin::FullText::Extractor->new( { plugin => $plugin } );
}

subtest 'normalize' => sub {
    plan tests => 4;
    my $x = extractor();
    is( $x->normalize("  un\n\tdeux   trois  "), 'un deux trois', 'whitespace collapsed and trimmed' );
    is( $x->normalize("a\x{2}b\x{3}c\x{0}d"),    'a b c d',       'control characters (highlight markers) removed' );
    is( $x->normalize(undef),                    '',              'undef gives an empty string' );
    $x = extractor( max_chars => 5 );
    is( $x->normalize('abcdefghij'), 'abcde', 'truncated to max_chars' );
};

subtest '_decode' => sub {
    plan tests => 3;
    my $text = 'Pénalité mineure';
    is( Koha::Plugin::FullText::Extractor::_decode( encode( 'UTF-8', $text ) ), $text, 'UTF-8 by default' );
    is(
        Koha::Plugin::FullText::Extractor::_decode( encode( 'ISO-8859-1', $text ), 'ISO-8859-1' ), $text,
        'declared charset'
    );
    is(
        Koha::Plugin::FullText::Extractor::_decode( encode( 'ISO-8859-1', $text ), 'UTF-8' ), $text,
        'invalid UTF-8 falls back to ISO-8859-1'
    );
};

subtest '_html_to_text' => sub {
    plan tests => 3;
    my $text = Koha::Plugin::FullText::Extractor::_html_to_text(
        '<html><head><style>p{}</style><script>var x;</script></head><body><p>Mise en <b>échec</b></p><noscript>activer JS</noscript></body></html>'
    );
    like( $text, qr/Mise en\s*échec/, 'text kept' );
    unlike( $text, qr/var x|p\{\}/, 'script and style removed' );
    unlike( $text, qr/activer JS/,  'noscript removed' );
};

subtest '_type_from_filename' => sub {
    plan tests => 5;
    my $f = \&Koha::Plugin::FullText::Extractor::_type_from_filename;
    is( $f->('https://x.org/a/Rapport.PDF?v=2#p3'), 'application/pdf',      'extension, case, query and fragment' );
    is( $f->('livre.epub'),                         'application/epub+zip', 'epub' );
    is( $f->('fichier.inconnu'),                    undef,                  'unknown extension' );
    is( $f->('sans-extension'),                     undef,                  'no extension' );
    is( $f->(undef),                                undef,                  'undef' );
};

subtest 'method and limits' => sub {
    plan tests => 7;
    is( extractor( extraction_method => 'local' )->method,         'local',         'configured local' );
    is( extractor( extraction_method => 'elasticsearch' )->method, 'elasticsearch', 'configured elasticsearch' );
    is(
        extractor( extraction_method => 'auto', _has_attachment => 1 )->method, 'elasticsearch',
        'auto with attachment'
    );
    is( extractor( extraction_method => 'auto', _has_attachment => 0 )->method, 'local', 'auto without attachment' );
    $es->mock( has_attachment_processor => sub { die "ES down\n" } );
    is( extractor( extraction_method => 'auto' )->method, 'local', 'auto when Elasticsearch fails' );
    $es->mock( has_attachment_processor => sub { $conf{_has_attachment} } );
    is( extractor()->max_bytes,                   50 * 1024 * 1024, 'default max_bytes' );
    is( extractor( max_file_mb => 2 )->max_bytes, 2 * 1024 * 1024,  'configured max_bytes' );
};

subtest 'to_text' => sub {
    plan tests => 8;
    my $x = extractor( extraction_method => 'local' );
    is_deeply(
        [ $x->to_text( { content_type => 'text/plain', bytes => encode( 'UTF-8', 'é' ) } ) ],
        [ 'é', 'text/plain' ], 'plain text'
    );
    my ( $text, $type ) = $x->to_text( { content_type => 'text/html', bytes => '<p>Bonjour</p>' } );
    is_deeply( [ $text, $type ], [ 'Bonjour', 'text/html' ], 'HTML by content type' );
    ( $text, $type ) = $x->to_text( { bytes => "  <!DOCTYPE html><html><body>Salut</body></html>" } );
    is_deeply( [ $text, $type ], [ 'Salut', 'text/html' ], 'HTML detected without content type' );
    throws_ok { $x->to_text( { content_type => 'application/msword', bytes => 'xx' } ) }
    qr/non pris en charge.*application\/msword/, 'local extraction refuses Word';

    my $local = Test::MockModule->new('Koha::Plugin::FullText::Extractor');
    $local->mock( pdftotext_path => sub { return } );
    throws_ok { $x->to_text( { bytes => "%PDF-1.4 ..." } ) } qr/pdftotext introuvable/, 'PDF without pdftotext';
    $local->mock( pdf_to_text => sub { 'texte du PDF' } );
    is_deeply(
        [ $x->to_text( { bytes => "%PDF-1.4 ..." } ) ], [ 'texte du PDF', 'application/pdf' ],
        'PDF detected by its signature'
    );

    $x = extractor( extraction_method => 'elasticsearch' );
    is_deeply(
        [ $x->to_text( { content_type => 'application/msword', bytes => '1234' } ) ],
        [ 'texte ES de 4 octets', 'application/pdf' ],
        'elasticsearch method uses the attachment processor'
    );
    ( $text, $type ) = $x->to_text( { content_type => 'text/html; charset=utf-8', bytes => '<b>Ici</b>' } );
    is( $text, 'Ici', 'HTML never goes to Elasticsearch' );
};

my $ua = Test::MockModule->new('LWP::UserAgent');

sub response {
    my ( $code, $content, %headers ) = @_;
    my $r = HTTP::Response->new( $code, undef, [%headers], $content );
    return $r;
}

subtest 'fetch (HTTP)' => sub {
    plan tests => 6;
    my $x = extractor();
    $ua->mock(
        get => sub {
            response(
                200, 'contenu',
                'Content-Type'  => 'text/plain; charset=ISO-8859-1',
                'ETag'          => '"abc"',
                'Last-Modified' => 'Tue, 01 Dec 2026 10:00:00 GMT'
            );
        }
    );
    my $file = $x->fetch( { url => 'https://example.org/a.txt' } );
    is( $file->{bytes},         'contenu',                       'content' );
    is( $file->{content_type},  'text/plain',                    'content type without charset' );
    is( $file->{charset},       'ISO-8859-1',                    'charset' );
    is( $file->{etag},          '"abc"',                         'ETag' );
    is( $file->{last_modified}, 'Tue, 01 Dec 2026 10:00:00 GMT', 'Last-Modified' );

    $ua->mock( get => sub { response( 404, 'absent' ) } );
    throws_ok { $x->fetch( { url => 'https://example.org/absent' } ) } qr/^HTTP 404/, 'HTTP error';
};

subtest 'fetch (too big, unknown type)' => sub {
    plan tests => 2;
    my $x = extractor( max_file_mb => 1 );
    $ua->mock( get => sub { response( 200, 'debut', 'Client-Aborted' => 'max' ) } );
    throws_ok { $x->fetch( { url => 'https://example.org/gros.pdf' } ) } qr/trop gros \(plus de 1 Mo\)/, 'size limit';
    $ua->mock( get => sub { response( 200, '%PDF-' ) } );
    is(
        $x->fetch( { url => 'https://example.org/b.pdf?x=1' } )->{content_type},
        'application/pdf', 'type from the URL when the server does not send one'
    );
};

subtest 'extract' => sub {
    plan tests => 7;
    my $x = extractor( extraction_method => 'local' );
    $ua->mock(
        get => sub { response( 200, "  Bonjour\n le   monde ", 'Content-Type' => 'text/plain', ETag => '"e1"' ) } );
    my $r = $x->extract( { url => 'https://example.org/a.txt' } );
    is( $r->{status},       'ok',                                'ok' );
    is( $r->{text},         'Bonjour le monde',                  'normalized text' );
    is( $r->{etag},         '"e1"',                              'ETag kept' );
    is( $r->{content_sha1}, sha1_hex("  Bonjour\n le   monde "), 'checksum of the content' );

    $ua->mock( get => sub { response( 200, "   ", 'Content-Type' => 'text/plain' ) } );
    is( $x->extract( { url => 'https://example.org/vide.txt' } )->{status}, 'empty', 'no text gives empty' );

    $ua->mock( get => sub { response( 500, 'erreur' ) } );
    $r = $x->extract( { url => 'https://example.org/erreur' } );
    is( $r->{status}, 'error', 'error' );
    like( $r->{error}, qr/^HTTP 500/, 'error message without trailing newline' );
};

subtest 'has_changed' => sub {
    plan tests => 7;
    my $x = extractor();
    my %doc =
        ( url => 'https://example.org/a', etag => '"v1"', last_modified => 'L1', content_sha1 => sha1_hex('abc') );

    is( $x->has_changed( { %doc, upload_hash => 'f00' } ), 0, 'uploaded files never change' );

    $ua->mock( head => sub { response( 200, '', ETag => '"v1"' ) } );
    is( $x->has_changed( \%doc ), 0, 'same ETag' );
    $ua->mock( head => sub { response( 200, '', ETag => '"v2"' ) } );
    is( $x->has_changed( \%doc ), 1, 'different ETag' );
    $ua->mock( head => sub { response( 200, '', 'Last-Modified' => 'L2' ) } );
    is( $x->has_changed( { %doc, etag => undef } ), 1, 'different Last-Modified' );
    $ua->mock( head => sub { response( 404, '' ) } );
    is( $x->has_changed( \%doc ), 1, 'HEAD failure counts as changed' );

    $ua->mock( head => sub { response( 200, '' ) } );
    $ua->mock( get  => sub { response( 200, 'abc' ) } );
    is( $x->has_changed( \%doc ), 0, 'same content' );
    $ua->mock( get => sub { response( 200, 'abcd' ) } );
    is( $x->has_changed( \%doc ), 1, 'different content' );
};
