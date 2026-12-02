package Koha::Plugin::FullText::Extractor;

# Lecture des documents (URL externe ou fichier téléversé dans Koha) et
# extraction de leur texte, sans serveur Tika :
#   - « elasticsearch » : processeur attachment d'Elasticsearch (Tika intégré à ES)
#   - « local »         : pdftotext (poppler-utils) pour les PDF, HTML::TreeBuilder pour le HTML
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

use Digest::SHA qw( sha1_hex );
use Encode      qw( decode encode_utf8 );
use File::Temp;
use HTML::TreeBuilder;
use LWP::UserAgent;
use Try::Tiny;

use Koha::UploadedFiles;

our @PDFTOTEXT_PATHS = qw( /usr/bin/pdftotext /usr/local/bin/pdftotext );

sub new {
    my ( $class, $args ) = @_;
    return bless { plugin => $args->{plugin} }, $class;
}

sub plugin { return $_[0]->{plugin} }

sub pdftotext_path {
    for my $path (@PDFTOTEXT_PATHS) {
        return $path if -x $path;
    }
    return;
}

=encoding utf8

=head1 NAME

Koha::Plugin::FullText::Extractor - Lecture des documents et extraction de leur texte

=head1 API

=head2 Methods

=head3 method

Méthode réellement utilisée : « elasticsearch » ou « local ».
En mode « auto », Elasticsearch si le processeur attachment est disponible.

=cut

sub method {
    my ($self) = @_;
    return $self->{method} if $self->{method};
    my $configured = $self->plugin->conf('extraction_method') // 'auto';
    my $method     = $configured;
    if ( $configured eq 'auto' ) {
        my $has_attachment = try { $self->plugin->es->has_attachment_processor } catch { 0 };
        $method = $has_attachment ? 'elasticsearch' : 'local';
    }
    return $self->{method} = $method;
}

sub max_bytes {
    my ($self) = @_;
    my $mb = $self->plugin->conf('max_file_mb');
    $mb = 50 unless $mb && $mb =~ /^\d+$/;
    return $mb * 1024 * 1024;
}

sub user_agent {
    my ($self) = @_;
    return $self->{ua} //= do {
        my $timeout = $self->plugin->conf('timeout');
        $timeout = 30 unless $timeout && $timeout =~ /^\d+$/;
        my $ua = LWP::UserAgent->new(
            timeout  => $timeout,
            max_size => $self->max_bytes,
            agent    => 'Koha-FullText/' . $Koha::Plugin::FullText::VERSION,
        );
        $ua->env_proxy;
        $ua;
    };
}

=head3 extract( $document )

$document : { id, url, upload_hash, ... } (rangée de la table des documents)

Retourne le résultat à enregistrer :
  { status => ok|empty|error, text, error, content_type, etag, last_modified, content_sha1 }

=cut

sub extract {
    my ( $self, $doc ) = @_;
    my %result;
    try {
        my $file = $self->fetch($doc);
        @result{qw( content_type etag last_modified )} = @$file{qw( content_type etag last_modified )};
        $result{content_sha1} = sha1_hex( $file->{bytes} );

        my ( $text, $detected_type ) = $self->to_text($file);
        $result{content_type} = $detected_type if $detected_type && !$result{content_type};
        $text = $self->normalize($text);

        if ( length $text ) {
            $result{status} = 'ok';
            $result{text}   = $text;
        } else {
            $result{status} = 'empty';
        }
    } catch {
        my $error = "$_";
        $error =~ s/\s+$//;
        $result{status} = 'error';
        $result{error}  = $error;
        $result{text}   = undef;
    };
    return \%result;
}

=head3 fetch( $document )

Retourne { bytes, content_type, filename, etag, last_modified, charset }.
Les fichiers téléversés dans Koha sont lus directement sur le disque (pas de
requête HTTP) ; seuls les fichiers publics sont acceptés.

=cut

sub fetch {
    my ( $self, $doc ) = @_;

    if ( my $hash = $doc->{upload_hash} ) {
        my $upload = Koha::UploadedFiles->search( { hashvalue => $hash } )->next
            or die "Fichier téléversé introuvable (id=$hash)\n";

        # Un fichier non public ne doit pas apparaître dans les extraits de l'OPAC.
        die "Fichier téléversé non public : il n'est pas indexé\n" unless $upload->public;
        my $path = $upload->full_path;
        my $size = -s $path;
        die "Fichier téléversé absent du disque : $path\n" unless defined $size;
        die sprintf( "Fichier trop gros (%.1f Mo)\n", $size / 1024 / 1024 ) if $size > $self->max_bytes;
        open my $fh, '<:raw', $path or die "Lecture impossible de $path : $!\n";
        local $/;
        my $bytes = <$fh>;
        close $fh;
        return {
            bytes        => $bytes,
            filename     => $upload->filename,
            content_type => _type_from_filename( $upload->filename ),
        };
    }

    my $response = $self->user_agent->get( $doc->{url} );
    die 'HTTP ' . $response->status_line . "\n" unless $response->is_success;
    die sprintf( "Fichier trop gros (plus de %d Mo)\n", $self->max_bytes / 1024 / 1024 )
        if ( $response->header('Client-Aborted') // '' ) eq 'max';

    my $content_type = $response->content_type;    # sans le charset
    return {
        bytes         => $response->content,
        content_type  => $content_type || _type_from_filename( $doc->{url} ),
        charset       => $response->content_charset,
        etag          => scalar $response->header('ETag'),
        last_modified => scalar $response->header('Last-Modified'),
        filename      => $doc->{url},
    };
}

=head3 has_changed( $document )

Pour la tâche nocturne : vrai si l'URL externe semble avoir changé depuis la
dernière extraction (ETag, Last-Modified, sinon contenu).

=cut

sub has_changed {
    my ( $self, $doc ) = @_;
    return 0 if $doc->{upload_hash};

    my $response = $self->user_agent->head( $doc->{url} );
    return 1 unless $response->is_success;

    my $etag          = $response->header('ETag');
    my $last_modified = $response->header('Last-Modified');
    if ( $etag && $doc->{etag} ) {
        return $etag ne $doc->{etag} ? 1 : 0;
    }
    if ( $last_modified && $doc->{last_modified} ) {
        return $last_modified ne $doc->{last_modified} ? 1 : 0;
    }

    # Ni ETag ni Last-Modified : on compare le contenu.
    my $file = $self->fetch($doc);
    return sha1_hex( $file->{bytes} ) ne ( $doc->{content_sha1} // '' ) ? 1 : 0;
}

=head3 to_text( $file )

Retourne ( $texte, $content_type_détecté ).

=cut

sub to_text {
    my ( $self, $file ) = @_;
    my $type = lc( $file->{content_type} // '' );

    # Texte et HTML : lus directement, sans passer par Elasticsearch.
    if ( $type =~ m{^text/plain} ) {
        return ( _decode( $file->{bytes}, $file->{charset} ), $type );
    }
    if ( $type =~ m{html} || ( !$type && $file->{bytes} =~ /\A\s*<(?:!doctype\s+html|html)/i ) ) {
        return ( _html_to_text( _decode( $file->{bytes}, $file->{charset} ) ), 'text/html' );
    }

    if ( $self->method eq 'elasticsearch' ) {
        return $self->plugin->es->extract_attachment( $file->{bytes} );
    }

    if ( $type eq 'application/pdf' || $file->{bytes} =~ /\A%PDF-/ ) {
        return ( $self->pdf_to_text( $file->{bytes} ), 'application/pdf' );
    }

    die "Type de document non pris en charge par l'extraction locale : " . ( $type || 'inconnu' ) . "\n";
}

sub pdf_to_text {
    my ( $self, $bytes ) = @_;
    my $pdftotext = $self->pdftotext_path
        or die "pdftotext introuvable : installer poppler-utils ou utiliser l'extraction Elasticsearch\n";

    my $tmp = File::Temp->new( SUFFIX => '.pdf' );
    binmode $tmp;
    print {$tmp} $bytes;
    close $tmp;

    open my $out, '-|', $pdftotext, '-q', '-enc', 'UTF-8', $tmp->filename, '-'
        or die "Exécution de pdftotext impossible : $!\n";
    local $/;
    my $text = <$out>;
    close $out;
    die "pdftotext a échoué (code " . ( $? >> 8 ) . ")\n" if $?;
    return decode( 'UTF-8', $text // '' );
}

=head3 normalize( $text )

Espaces regroupés, longueur limitée à max_chars caractères.

=cut

sub normalize {
    my ( $self, $text ) = @_;
    $text //= '';
    $text =~
        s/[\x{0}-\x{8}\x{B}\x{C}\x{E}-\x{1F}]/ /g;    # caractères de contrôle (dont les marqueurs de mise en évidence)
    $text =~ s/\s+/ /g;
    $text =~ s/^ | $//g;
    my $max = $self->plugin->es->max_chars;
    $text = substr( $text, 0, $max ) if length $text > $max;
    return $text;
}

sub _decode {
    my ( $bytes, $charset ) = @_;
    $charset ||= 'UTF-8';
    my $text = try { decode( $charset, $bytes, Encode::FB_CROAK ) } catch { undef };
    $text //= try { decode( 'UTF-8', $bytes, Encode::FB_CROAK ) } catch { undef };
    $text //= decode( 'ISO-8859-1', $bytes );
    return $text;
}

sub _html_to_text {
    my ($html) = @_;
    my $tree = HTML::TreeBuilder->new;
    $tree->ignore_unknown(0);
    $tree->parse($html);
    $tree->eof;
    $_->delete for $tree->look_down( _tag => qr/^(?:script|style|noscript)$/ );
    my $text = $tree->as_text( skip_dels => 1 );
    $tree->delete;
    return $text;
}

my %TYPES = (
    pdf  => 'application/pdf',
    htm  => 'text/html',
    html => 'text/html',
    txt  => 'text/plain',
    doc  => 'application/msword',
    docx => 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
    odt  => 'application/vnd.oasis.opendocument.text',
    rtf  => 'application/rtf',
    ppt  => 'application/vnd.ms-powerpoint',
    pptx => 'application/vnd.openxmlformats-officedocument.presentationml.presentation',
    xls  => 'application/vnd.ms-excel',
    xlsx => 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
    epub => 'application/epub+zip',
);

sub _type_from_filename {
    my ($name) = @_;

    # undef explicite : la valeur sert dans des listes clé => valeur, une
    # liste vide décalerait les clés.
    return undef unless defined $name;          ## no critic (ProhibitExplicitReturnUndef)
    $name =~ s/[?#].*//;
    return undef unless $name =~ /\.(\w+)$/;    ## no critic (ProhibitExplicitReturnUndef)
    return $TYPES{ lc $1 };
}

1;
