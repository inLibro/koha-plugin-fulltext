package Koha::Plugin::FullText::KeywordSearch;

# Inclusion du champ full_text dans la recherche par mot-clé de Koha.
#
# La recherche par mot-clé n'interroge que les champs que retourne
# Koha::SearchEngine::Elasticsearch::QueryBuilder::_search_fields. Deux modes :
#
# - hook : Koha offre le hook elasticsearch_search_fields (patch proposé à la
#   communauté). Le plugin y ajoute full_text ; rien n'est déclaré dans les
#   correspondances de Koha, et le champ garde la définition simple créée par
#   le plugin.
#
# - declared : pas de hook. Le plugin déclare full_text comme champ de
#   recherche de Koha, avec une correspondance MARC fictive (aucune notice n'a
#   de valeur à cet endroit : c'est le plugin qui remplit le champ). Koha lui
#   impose alors ses sous-champs (phrase, autocomplete, raw, ci_raw) ; le texte
#   est découpé en morceaux pour respecter la limite de Lucene (32 766 octets
#   par terme) et raw/ci_raw reçoivent ignore_above.
#
# - off : l'inclusion est désactivée dans la configuration ; full_text reste
#   interrogeable par l'index « Plein texte ».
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

use Encode ();

use C4::Context;
use Koha::Caches;
use Koha::Database;
use Koha::SearchEngine;
use Koha::SearchEngine::Elasticsearch;
use Koha::SearchEngine::Elasticsearch::QueryBuilder;

use Koha::Plugin::FullText::Elasticsearch;

# Correspondance MARC fictive : sous-champ en majuscule d'une étiquette
# locale, jamais utilisé dans les notices. Même s'il l'était, le plugin
# remplace toujours la valeur du champ full_text dans le document ES.
use constant DUMMY_MARC_FIELD => '999Z';

# Méthode publique ajoutée à QueryBuilder par le patch communautaire qui
# appelle le hook elasticsearch_search_fields. Sa présence suffit à détecter
# le hook, même dans une version de Koha où le patch a été rétroporté.
use constant HOOK_METHOD => 'plugin_search_fields';

# Libellé du champ dans les correspondances de Koha. Les versions 1.0.4 et
# antérieures, sans « use utf8 », l'enregistraient doublement encodé.
use constant LABEL          => 'Texte intégral';
use constant LABEL_MOJIBAKE => Encode::decode( 'ISO-8859-1', Encode::encode( 'UTF-8', 'Texte intégral' ) );

# Délai entre deux synchronisations dans un même processus (secondes).
our $SYNC_TTL = 300;
our $last_sync;

sub new {
    my ( $class, $args ) = @_;
    return bless { plugin => $args->{plugin} }, $class;
}

sub plugin { return $_[0]->{plugin} }

sub field { return Koha::Plugin::FullText::Elasticsearch::FIELD }

sub has_hook {
    return Koha::SearchEngine::Elasticsearch::QueryBuilder->can(HOOK_METHOD) ? 1 : 0;
}

sub enabled {
    my ($self) = @_;
    return $self->plugin->conf('keyword_search') ? 1 : 0;
}

=encoding utf8

=head1 NAME

Koha::Plugin::FullText::KeywordSearch - Inclusion de full_text dans la recherche par mot-clé de Koha

=head1 API

=head2 Methods

=head3 mode

  hook | declared | off

=cut

sub mode {
    my ($self) = @_;
    return 'off' unless $self->enabled;
    return $self->has_hook ? 'hook' : 'declared';
}

sub weight {
    my ($self) = @_;
    my $weight = $self->plugin->conf('keyword_weight');
    return ( defined $weight && $weight =~ /^\d+(?:\.\d+)?$/ && $weight > 0 ) ? $weight : undef;
}

=head3 search_fields( { index => ..., is_opac => ... } )

Réponse au hook elasticsearch_search_fields : [ [ nom, poids ] ].

=cut

sub search_fields {
    my ( $self, $params ) = @_;
    return [] unless ( $params->{index} // '' ) eq $Koha::SearchEngine::BIBLIOS_INDEX;
    return [] unless $self->mode eq 'hook';
    my $weight = $self->weight;
    return [ [ $self->field, defined $weight ? $weight : () ] ];
}

sub _marc_type {
    return lc( C4::Context->preference('marcflavour') // 'marc21' );
}

sub _rs {
    my ( $self, $name ) = @_;
    return Koha::Database->schema->resultset($name);
}

=head3 declaration

État de la déclaration dans les correspondances de Koha :

  { field => 0|1, ours => 0|1, foreign => 0|1, search => 0|1 }

C<ours> : le champ est relié à la correspondance fictive du plugin.
C<foreign> : le champ a d'autres correspondances, créées par quelqu'un d'autre ;
le plugin n'y touche pas.

=cut

sub declaration {
    my ($self) = @_;
    my %state = ( field => 0, ours => 0, foreign => 0, search => 0 );

    my $field = $self->_rs('SearchField')->find( { name => $self->field } ) or return \%state;
    $state{field} = 1;

    my $links = $self->_rs('SearchMarcToField')->search(
        { search_field_id => $field->id },
        { prefetch        => 'search_marc_map' }
    );
    while ( my $link = $links->next ) {
        my $map = $link->search_marc_map;
        if (   $map->index_name eq $Koha::SearchEngine::BIBLIOS_INDEX
            && $map->marc_type eq $self->_marc_type
            && $map->marc_field eq DUMMY_MARC_FIELD )
        {
            $state{ours}   = 1;
            $state{search} = $link->get_column('search') ? 1 : 0;
        } else {
            $state{foreign} = 1;
        }
    }
    return \%state;
}

=head3 sync( { force => 1 } )

Met les correspondances de Koha en accord avec le mode : déclare le champ en
mode declared, retire la déclaration du plugin dans les autres modes. Rappelé
régulièrement, car « Réinitialiser les correspondances » dans l'administration
efface la déclaration. Retourne 1 si quelque chose a changé.

=cut

sub sync {
    my ( $self, $args ) = @_;
    return 0
        if !$args->{force}
        && $last_sync
        && time - $last_sync < $SYNC_TTL;

    my $changed = $self->mode eq 'declared' ? $self->declare : $self->undeclare;
    $last_sync = time;
    return $changed;
}

sub declare {
    my ($self)  = @_;
    my $schema  = Koha::Database->schema;
    my $changed = 0;

    $schema->txn_do(
        sub {
            my $weight = $self->weight;
            my $field  = $self->_rs('SearchField')->find( { name => $self->field } );
            if ( !$field ) {
                $field = $self->_rs('SearchField')->create(
                    {
                        name         => $self->field,
                        label        => LABEL,
                        type         => '',
                        weight       => $weight,
                        staff_client => 1,
                        opac         => 1,
                        mandatory    => 0,
                    }
                );
                $changed = 1;
            } else {
                my %update;
                $update{weight} = $weight if ( $field->weight // 0 ) != ( $weight // 0 );
                $update{label}  = LABEL   if ( $field->label  // '' ) eq LABEL_MOJIBAKE;
                if (%update) {
                    $field->update( \%update );
                    $changed = 1;
                }
            }

            my $map = $self->_rs('SearchMarcMap')->find_or_create(
                {
                    index_name => $Koha::SearchEngine::BIBLIOS_INDEX,
                    marc_type  => $self->_marc_type,
                    marc_field => DUMMY_MARC_FIELD,
                },
                { key => 'index_name' }
            );

            my $link = $self->_rs('SearchMarcToField')->find(
                {
                    search_marc_map_id => $map->id,
                    search_field_id    => $field->id,
                    filter             => '',
                }
            );
            my %flags = ( search => 1, facet => 0, suggestible => 0, sort => 0 );
            if ( !$link ) {
                $self->_rs('SearchMarcToField')->create(
                    {
                        search_marc_map_id => $map->id,
                        search_field_id    => $field->id,
                        filter             => '',
                        %flags,
                    }
                );
                $changed = 1;
            } elsif ( grep { ( $link->get_column($_) // 0 ) != $flags{$_} } keys %flags ) {
                $link->update( \%flags );
                $changed = 1;
            }
        }
    );

    Koha::SearchEngine::Elasticsearch->clear_search_fields_cache if $changed;
    return $changed;
}

sub undeclare {
    my ($self)  = @_;
    my $schema  = Koha::Database->schema;
    my $changed = 0;

    $schema->txn_do(
        sub {
            my $field = $self->_rs('SearchField')->find( { name => $self->field } ) or return;
            my $map   = $self->_rs('SearchMarcMap')->find(
                {
                    index_name => $Koha::SearchEngine::BIBLIOS_INDEX,
                    marc_type  => $self->_marc_type,
                    marc_field => DUMMY_MARC_FIELD,
                },
                { key => 'index_name' }
            ) or return;

            my $link = $self->_rs('SearchMarcToField')->find(
                {
                    search_marc_map_id => $map->id,
                    search_field_id    => $field->id,
                    filter             => '',
                }
            ) or return;
            $link->delete;
            $changed = 1;

            # Le champ n'est supprimé que s'il ne sert plus à rien d'autre.
            $field->delete
                unless $self->_rs('SearchMarcToField')->search( { search_field_id => $field->id } )->count;
            $map->delete
                unless $self->_rs('SearchMarcToField')->search( { search_marc_map_id => $map->id } )->count;
        }
    );

    Koha::SearchEngine::Elasticsearch->clear_search_fields_cache if $changed;
    return $changed;
}

=head3 status

  { mode => ..., hook => 0|1, declaration => { ... } }

=cut

sub status {
    my ($self) = @_;
    return {
        mode        => $self->mode,
        hook        => $self->has_hook,
        declaration => $self->declaration,
    };
}

1;
