package Koha::Plugin::FullText::Elasticsearch;

# Accès à Elasticsearch : champ full_text dans l'index des notices,
# processeur « attachment » (extraction de texte par Tika intégré à ES),
# requêtes d'extraits (highlight).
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

use JSON;
use MIME::Base64 qw( encode_base64 );

use C4::Context;
use Koha::SearchEngine;
use Koha::SearchEngine::Elasticsearch;

# Délai entre deux vérifications du champ dans un même processus (secondes).
our $MAPPING_CHECK_TTL = 300;
our %mapping_checked;    # index_name => epoch

# Marqueurs de mise en évidence, remplacés par <mark> dans le JavaScript.
our $HL_PRE  = "\x{2}";
our $HL_POST = "\x{3}";

sub new {
    my ( $class, $args ) = @_;
    my $koha_es = Koha::SearchEngine::Elasticsearch->new( { index => $Koha::SearchEngine::BIBLIOS_INDEX } );
    return bless {
        plugin  => $args->{plugin},
        koha_es => $koha_es,
    }, $class;
}

sub client {
    my ($self) = @_;
    return $self->{koha_es}->get_elasticsearch;
}

sub index_name {
    my ($self) = @_;
    return $self->{koha_es}->index_name;
}

use constant FIELD => q{full_text};

sub field { return FIELD }

# Taille des morceaux de texte, en caractères. Un sous-champ keyword ou à
# tokenizer keyword (raw, ci_raw, phrase) garde chaque valeur entière comme un
# seul terme, limité à 32 766 octets par Lucene. 6 000 caractères font au plus
# 24 000 octets en UTF-8, ce qui laisse de la marge aux normaliseurs.
use constant CHUNK_CHARS => 6000;

# ignore_above appliqué aux sous-champs keyword que Koha ajoute au champ.
use constant KEYWORD_IGNORE_ABOVE => 256;

=encoding utf8

=head1 NAME

Koha::Plugin::FullText::Elasticsearch - Accès à Elasticsearch (champ full_text, processeur attachment, extraits)

=head1 API

=head2 Methods

=head3 chunk_text( $text )

Découpe le texte en morceaux d'au plus CHUNK_CHARS caractères, si possible
sur une espace.

=cut

sub chunk_text {
    my ( $class, $text ) = @_;
    return () unless defined $text && length $text;
    my $size = CHUNK_CHARS;
    my $len  = length $text;
    my @chunks;
    my $pos = 0;
    while ( $pos < $len ) {
        if ( $len - $pos <= $size ) {
            push @chunks, substr( $text, $pos );
            last;
        }
        my $cut = rindex( $text, ' ', $pos + $size );
        $cut = $pos + $size if $cut <= $pos + $size / 2;
        push @chunks, substr( $text, $pos, $cut - $pos );
        $pos = $cut;
        $pos++ while $pos < $len && substr( $text, $pos, 1 ) eq ' ';
    }
    return @chunks;
}

sub max_chars {
    my ($self) = @_;
    my $max = $self->{plugin}->conf('max_chars');
    return ( $max && $max =~ /^\d+$/ ) ? $max : 1_000_000;
}

# Limite de mise en évidence : le texte plus une marge pour les séparateurs
# que compte Elasticsearch entre les morceaux.
sub highlight_max {
    my ($self) = @_;
    my $max = $self->max_chars;
    return $max + int( $max / CHUNK_CHARS ) + 1000;
}

=head3 field_definition

Le champ utilise l'analyseur français de Koha (analyzer_standard : ICU,
élision, racinisation), sans les sous-champs keyword et autocomplete que Koha
ajoute à ses propres champs : un keyword ne peut pas dépasser 32 766 octets
(limite de Lucene), et l'autocomplétion sur des textes entiers alourdirait
l'index pour rien.

=cut

sub field_definition {
    return {
        type            => 'text',
        analyzer        => 'analyzer_standard',
        search_analyzer => 'analyzer_standard',
    };
}

=head3 mapping_status

  { exists => 0|1, ok => 0|1, type => ..., analyzer => ..., highlight_max => ...,
    subfields => [ ... ], keyword_subfields => { raw => 0|1, ... } }

C<subfields> : sous-champs présents, ajoutés par Koha quand le champ est
déclaré dans ses correspondances. C<keyword_subfields> : sous-champs keyword,
avec 1 si ignore_above est réglé.

=cut

sub mapping_status {
    my ($self) = @_;
    my $es     = $self->client;
    my $index  = $self->index_name;
    my $field  = $self->field;

    my %status = ( index => $index, exists => 0, ok => 0 );

    my $response = $es->indices->get_field_mapping( index => $index, fields => $field );
    for my $index_mapping ( values %$response ) {
        my $mapping = $index_mapping->{mappings}{$field}{mapping}{$field} or next;
        $status{exists}     = 1;
        $status{type}       = $mapping->{type};
        $status{analyzer}   = $mapping->{analyzer} // 'standard';
        $status{ok}         = ( $status{type} eq 'text' && $status{analyzer} eq 'analyzer_standard' ) ? 1 : 0;
        $status{definition} = $mapping;

        my $subfields = $mapping->{fields} // {};
        $status{subfields} = [ sort keys %$subfields ];
        for my $name ( keys %$subfields ) {
            next unless ( $subfields->{$name}{type} // '' ) eq 'keyword';
            my $ignore_above = $subfields->{$name}{ignore_above};
            $status{keyword_subfields}{$name} =
                ( defined $ignore_above && $ignore_above <= KEYWORD_IGNORE_ABOVE ) ? 1 : 0;
        }
    }
    $status{subfields}         //= [];
    $status{keyword_subfields} //= {};

    my $settings = $es->indices->get_settings(
        index         => $index, name => 'index.highlight.max_analyzed_offset',
        flat_settings => 1
    );
    for my $index_settings ( values %$settings ) {
        $status{highlight_max} = $index_settings->{settings}{'index.highlight.max_analyzed_offset'};
    }
    $status{highlight_max} //= 1_000_000;    # défaut d'Elasticsearch
    $status{highlight_ok} = $status{highlight_max} >= $self->highlight_max ? 1 : 0;

    return \%status;
}

=head3 ensure_mapping( { force_settings => 1 } )

Ajoute le champ full_text à l'index s'il n'existe pas et ajuste
index.highlight.max_analyzed_offset à la taille maximale du texte (sinon la
mise en évidence échoue sur les textes de plus de 1 000 000 caractères).

Si Koha a ajouté ses sous-champs keyword (raw, ci_raw : champ déclaré dans
ses correspondances), règle leur ignore_above, un paramètre modifiable sur un
index existant : ces sous-champs ignorent alors le texte au lieu de le
stocker en double. Koha le remet à zéro quand il met à jour les
correspondances ; le plugin le règle de nouveau à l'indexation suivante.

Meurt si le champ existe avec une mauvaise définition : il faut alors
reconstruire l'index (rebuild_elasticsearch.pl -d -b).

=cut

sub ensure_mapping {
    my ( $self, $args ) = @_;
    my $index = $self->index_name;

    return 1
        if !$args->{force_settings}
        && $mapping_checked{$index}
        && time - $mapping_checked{$index} < $MAPPING_CHECK_TTL;

    my $es     = $self->client;
    my $status = $self->mapping_status;

    if ( !$status->{exists} ) {
        $es->indices->put_mapping(
            index => $index,
            body  => { properties => { $self->field => $self->field_definition } },
        );
    } elsif ( !$status->{ok} ) {
        die sprintf(
                  "Le champ %s de l'index %s a été créé avec une mauvaise définition (type %s, analyseur %s). "
                . "Reconstruire l'index : misc/search_tools/rebuild_elasticsearch.pl -d -b\n",
            $self->field, $index, $status->{type} // '?', $status->{analyzer} // '?'
        );
    }

    my @keyword_fixes = grep { !$status->{keyword_subfields}{$_} } keys %{ $status->{keyword_subfields} };
    if (@keyword_fixes) {
        my $definition = $status->{definition};
        my %fields     = map {
            $_ => {
                %{ $definition->{fields}{$_} },
                ignore_above => KEYWORD_IGNORE_ABOVE,
            }
        } @keyword_fixes;
        $es->indices->put_mapping(
            index => $index,
            body  => {
                properties => {
                    $self->field => {
                        type     => $definition->{type},
                        analyzer => $definition->{analyzer},
                        ( $definition->{search_analyzer} ? ( search_analyzer => $definition->{search_analyzer} ) : () ),
                        fields => \%fields,
                    }
                }
            },
        );
    }

    if ( !$status->{highlight_ok} ) {
        $es->indices->put_settings(
            index => $index,
            body  => { index => { highlight => { max_analyzed_offset => $self->highlight_max } } },
        );
    }

    $mapping_checked{$index} = time;
    return 1;
}

=head3 has_attachment_processor

Vrai si le processeur « attachment » est disponible sur les nœuds ES
(module intégré depuis ES 8.4 ; plugin ingest-attachment en ES 7 et OpenSearch).

=cut

sub has_attachment_processor {
    my ($self) = @_;
    return $self->{has_attachment} if defined $self->{has_attachment};
    my $info  = $self->client->nodes->info( metric => 'ingest' );
    my $found = 0;
    for my $node ( values %{ $info->{nodes} // {} } ) {
        $found = 1 if grep { ( $_->{type} // '' ) eq 'attachment' } @{ $node->{ingest}{processors} // [] };
    }
    return $self->{has_attachment} = $found;
}

=head3 extract_attachment( $bytes )

Extrait le texte d'un document binaire avec le processeur attachment, sans
rien indexer (pipeline simulé). Retourne ( $texte, $content_type ).

=cut

sub extract_attachment {
    my ( $self, $bytes ) = @_;
    my $response = $self->client->ingest->simulate(
        body => {
            pipeline => {
                processors => [
                    {
                        attachment => {
                            field         => 'data',
                            target_field  => 'attachment',
                            indexed_chars => $self->max_chars,
                            properties    => [ 'content', 'content_type' ],
                        }
                    },
                    { remove => { field => 'data' } },
                ]
            },
            docs => [ { _source => { data => encode_base64( $bytes, '' ) } } ],
        }
    );
    my $doc = $response->{docs}[0] // {};
    if ( my $error = $doc->{error} ) {
        die 'Elasticsearch attachment : ' . ( $error->{reason} // $error->{type} // 'erreur inconnue' ) . "\n";
    }
    my $attachment = $doc->{doc}{_source}{attachment} // {};
    return ( $attachment->{content} // '', $attachment->{content_type} );
}

=head3 excerpts( { query => $q, biblionumbers => [...], opac => 0|1 } )

Retourne { biblionumber => [ fragments ] } pour les notices dont le texte
intégral contient des termes de la recherche. Les termes trouvés sont
entourés de \x02 et \x03.

=cut

sub excerpts {
    my ( $self, $args ) = @_;
    my @ids = @{ $args->{biblionumbers} // [] };
    return {} unless @ids && defined $args->{query} && length $args->{query};

    my @filter = ( { ids => { values => [ map { "$_" } @ids ] } } );
    if ( $args->{opac} && C4::Context->preference('OpacSuppression') ) {
        push @filter, { bool => { must_not => { term => { suppress => JSON::true } } } };
    }

    my $field    = $self->field;
    my $response = $self->client->search(
        index => $self->index_name,
        body  => {
            size    => scalar @ids,
            _source => JSON::false,
            query   => {
                bool => {
                    filter => \@filter,
                    must   => {
                        simple_query_string => {
                            query            => $args->{query},
                            fields           => [$field],
                            default_operator => 'or',
                        }
                    },
                }
            },
            highlight => {
                pre_tags  => [$HL_PRE],
                post_tags => [$HL_POST],
                fields    => {
                    $field => {
                        fragment_size       => 160,
                        number_of_fragments => 3,
                    }
                },
            },
        }
    );

    my %excerpts;
    for my $hit ( @{ $response->{hits}{hits} // [] } ) {
        my $fragments = $hit->{highlight}{$field} or next;
        $excerpts{ $hit->{_id} } = $fragments;
    }
    return \%excerpts;
}

1;
