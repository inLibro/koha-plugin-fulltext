package Koha::Plugin::FullText;

# Philippe Blouin, 2026 - InLibro
#
# Recherche plein texte (Elasticsearch) dans les ressources en ligne
# liées aux notices (856$u) et dans les fichiers téléversés dans Koha.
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

use base qw(Koha::Plugins::Base);

use CGI;
use JSON qw( encode_json decode_json );
use Try::Tiny;

use C4::Biblio qw( GetMarcFromKohaField );
use C4::Context;
use Koha::BackgroundJobs;
use Koha::Logger;
use Koha::SearchEngine;

use Koha::Plugin::FullText::Documents;
use Koha::Plugin::FullText::Elasticsearch;
use Koha::Plugin::FullText::Extractor;
use Koha::Plugin::FullText::KeywordSearch;

our $VERSION  = '1.0.6';
our $metadata = {
    name        => 'Recherche plein texte',
    author      => 'Philippe Blouin - InLibro',
    description =>
        'Recherche plein texte Elasticsearch dans les ressources en ligne (856$u) et les fichiers téléversés, avec extraits dans les résultats.',
    date_authored   => '2026-11-24',
    date_updated    => '2026-12-07',
    minimum_version => '25.05.00',
    maximum_version => undef,
    version         => $VERSION,
    namespace       => 'fulltext',
};

# Nom du champ Elasticsearch qui contient le texte extrait.
our $FIELD = Koha::Plugin::FullText::Elasticsearch::FIELD;

# Valeurs par défaut de la configuration.
our %DEFAULTS = (
    extraction_method => 'auto',       # auto | elasticsearch | local
    max_chars         => 5_000_000,    # taille maximale du texte indexé, en caractères
    max_file_mb       => 50,           # taille maximale d'un fichier, en Mo
    timeout           => 30,           # délai de téléchargement, en secondes
    url_tag           => '856',
    url_subfield      => 'u',
    recheck_days      => 30,           # revérification des URL externes par la tâche nocturne
    retry_errors      => 1,            # la tâche nocturne réessaie les documents en erreur
    opac_excerpts     => 1,
    intranet_excerpts => 1,
    keyword_search    => 1,            # inclure full_text dans la recherche par mot-clé
    keyword_weight    => '',           # poids dans le classement (vide = poids par défaut)
);

our @CONFIG_KEYS = qw(
    extraction_method max_chars max_file_mb timeout url_tag url_subfield
    recheck_days retry_errors opac_excerpts intranet_excerpts
    keyword_search keyword_weight
);

sub new {
    my ( $class, $args ) = @_;
    $args->{metadata} = $metadata;
    $args->{metadata}->{class} = $class;
    return $class->SUPER::new($args);
}

# Ne jamais créer l'objet CGI dans new : Koha instancie le plugin à chaque
# appel de hook (opac_js, intranet_js, etc.), et CGI->new lit le corps des
# requêtes POST, qui n'est alors plus disponible pour la page ou les autres
# plugins. Koha fournit l'objet CGI de la requête (argument cgi) pour
# configure et tool ; CGI->new ne sert qu'en dernier recours.
sub cgi {
    my ($self) = @_;
    return $self->{cgi} //= CGI->new;
}

sub conf {
    my ( $self, $key ) = @_;
    my $value = $self->retrieve_data($key);
    return ( defined $value && $value ne '' ) ? $value : $DEFAULTS{$key};
}

sub documents {
    my ($self) = @_;
    return $self->{_documents} //= Koha::Plugin::FullText::Documents->new( { plugin => $self } );
}

sub es {
    my ($self) = @_;
    return $self->{_es} //= Koha::Plugin::FullText::Elasticsearch->new( { plugin => $self } );
}

sub extractor {
    my ($self) = @_;
    return $self->{_extractor} //= Koha::Plugin::FullText::Extractor->new( { plugin => $self } );
}

sub keyword {
    my ($self) = @_;
    return $self->{_keyword} //= Koha::Plugin::FullText::KeywordSearch->new( { plugin => $self } );
}

sub uses_elasticsearch {
    return ( C4::Context->preference('SearchEngine') // '' ) eq 'Elasticsearch';
}

=encoding utf8

=head1 NAME

Koha::Plugin::FullText - Recherche plein texte (Elasticsearch) dans les ressources liées aux notices

=head1 API

=head2 Installation

=cut

sub install {
    my ( $self, $args ) = @_;
    $self->documents->create_tables;
    $self->_sync_keyword_quietly( { force => 1 } );
    $self->_ensure_mapping_quietly;
    return 1;
}

sub upgrade {
    my ( $self, $args ) = @_;
    $self->documents->create_tables;
    $self->_sync_keyword_quietly( { force => 1 } );
    $self->_ensure_mapping_quietly;
    return 1;
}

sub uninstall {
    my ( $self, $args ) = @_;

    # Le champ full_text reste dans l'index Elasticsearch jusqu'à la prochaine
    # reconstruction (rebuild_elasticsearch.pl -d) : ES ne permet pas d'enlever un champ.
    $self->documents->drop_tables;
    try {
        $self->keyword->undeclare;
    } catch {
        Koha::Logger->get->warn("FullText: impossible de retirer le champ des correspondances de Koha : $_");
    };
    return 1;
}

sub _sync_keyword_quietly {
    my ( $self, $args ) = @_;
    return unless $self->uses_elasticsearch;
    try {
        $self->keyword->sync($args);
    } catch {
        Koha::Logger->get->warn("FullText: impossible de synchroniser les correspondances de Koha : $_");
    };
    return;
}

sub _ensure_mapping_quietly {
    my ($self) = @_;
    return unless $self->uses_elasticsearch;
    try {
        $self->es->ensure_mapping;
    } catch {
        Koha::Logger->get->warn("FullText: impossible de préparer l'index Elasticsearch : $_");
    };
    return;
}

=head2 Hooks d'indexation

=head3 before_index_action

Appelé par Koha avant chaque envoi de notices à Elasticsearch. On s'assure que
le champ full_text existe dans l'index avec le bon analyseur avant qu'ES ne le
crée lui-même avec un mauvais analyseur (par exemple après un
rebuild_elasticsearch.pl -d).

=cut

sub before_index_action {
    my ( $self, $params ) = @_;
    my $payload = $params->{payload} // {};
    return unless ( $payload->{engine} // '' ) eq 'Elasticsearch';
    return unless ( $payload->{index}  // '' ) eq $Koha::SearchEngine::BIBLIOS_INDEX;
    $self->_sync_keyword_quietly;
    $self->_ensure_mapping_quietly;
    return;
}

=head3 elasticsearch_to_document

Ajoute dans le document ES le texte extrait des documents liés à la notice.
Ne lit que le cache : l'indexation n'attend jamais un téléchargement. Les
documents encore inconnus sont mis en attente ; une tâche de fond les extrait,
puis relance l'indexation de la notice.

=cut

sub elasticsearch_to_document {
    my ( $self, $params ) = @_;
    return unless ( $params->{index} // '' ) eq $Koha::SearchEngine::BIBLIOS_INDEX;

    my $record   = $params->{record}   or return;
    my $document = $params->{document} or return;

    try {
        my $biblionumber = $self->biblionumber_from_record($record) or return;
        my @urls         = $self->urls_from_record($record);

        my $result = $self->documents->link_biblio( $biblionumber, \@urls );

        # Le texte est envoyé en morceaux : un champ déclaré dans Koha a des
        # sous-champs qui gardent chaque valeur entière comme un seul terme,
        # limité à 32 766 octets par Lucene. Sans effet sur la recherche.
        my @chunks = map { Koha::Plugin::FullText::Elasticsearch->chunk_text($_) }
            grep { defined && length } map { $_->{text} } @{ $result->{ready} };

        # La valeur est toujours remplacée : en mode declared, Koha pourrait y
        # avoir mis le contenu de la correspondance MARC fictive.
        if (@chunks) {
            $document->{$FIELD} = \@chunks;
        } else {
            delete $document->{$FIELD};
        }

        $self->schedule_extraction if $result->{new_pending};
    } catch {
        Koha::Logger->get->warn("FullText: erreur pendant l'indexation : $_");
    };
    return;
}

=head3 elasticsearch_search_fields

Hook proposé à la communauté (appelé par
QueryBuilder::plugin_search_fields) : ajoute full_text aux champs de la
recherche par mot-clé. Jamais appelé par une version de Koha qui n'a pas le
hook ; le plugin déclare alors le champ dans les correspondances de Koha
(voir Koha::Plugin::FullText::KeywordSearch).

=cut

sub elasticsearch_search_fields {
    my ( $self, $params ) = @_;
    return [] unless $self->uses_elasticsearch;
    return $self->keyword->search_fields($params);
}

sub biblionumber_from_record {
    my ( $self, $record ) = @_;
    $self->{_bn_field} //= [ GetMarcFromKohaField('biblio.biblionumber') ];
    my ( $tag, $code ) = @{ $self->{_bn_field} };
    return unless $tag;
    my $field = $record->field($tag) or return;
    return $field->is_control_field ? $field->data : $field->subfield($code);
}

sub urls_from_record {
    my ( $self, $record ) = @_;
    my $tag  = $self->conf('url_tag');
    my $code = $self->conf('url_subfield');
    my %seen;
    my @urls;
    for my $field ( $record->field($tag) ) {
        for my $url ( $field->subfield($code) ) {
            next unless defined $url;
            $url =~ s/^\s+|\s+$//g;
            next unless $url =~ m{^https?://}i;
            push @urls, $url unless $seen{$url}++;
        }
    }
    return @urls;
}

=head2 Extraction en tâche de fond

=cut

sub background_tasks {
    return {
        extract => {
            class => 'Koha::Plugin::FullText::ExtractJob',
            name  => 'Extraction du texte intégral',
        },
    };
}

sub job_type { return 'plugin_fulltext_extract' }

=head3 schedule_extraction

Met en file une tâche d'extraction, sauf s'il y en a déjà une qui attend :
la tâche traite tous les documents en attente, une seule suffit.
Retourne l'id de la tâche (nouvelle ou déjà en attente).

=cut

sub schedule_extraction {
    my ($self) = @_;
    my $waiting = Koha::BackgroundJobs->search( { type => $self->job_type, status => 'new' } )->next;
    return $waiting->id if $waiting;
    require Koha::Plugin::FullText::ExtractJob;
    return Koha::Plugin::FullText::ExtractJob->new->enqueue(
        {
            job_size => $self->documents->count_by_status('pending') || 1,
            job_args => {},
        }
    );
}

=head3 cronjob_nightly

Appelé par misc/cronjobs/plugins_nightly.pl. Nettoie les documents qui ne sont
plus liés à aucune notice, remet en attente les URL externes qui ont changé
(ETag / Last-Modified) et, selon la configuration, les documents en erreur.

=cut

sub cronjob_nightly {
    my ($self) = @_;
    return unless $self->uses_elasticsearch;

    $self->_sync_keyword_quietly( { force => 1 } );

    my $docs = $self->documents;
    $docs->delete_orphans;

    $docs->set_status_where( { status => 'error' }, 'pending' ) if $self->conf('retry_errors');

    for my $doc ( @{ $docs->due_for_recheck( $self->conf('recheck_days') ) } ) {
        my $changed = try { $self->extractor->has_changed($doc) } catch { 0 };
        if ($changed) {
            $docs->set_status( $doc->{id}, 'pending' );
        } else {
            $docs->touch_checked( $doc->{id} );
        }
    }

    $self->schedule_extraction if $docs->count_by_status('pending');
    return;
}

=head2 Interface

=head3 opac_js / intranet_js

Le script ajoute l'option « Plein texte » aux menus de recherche et, sur la page
de résultats, va chercher les extraits par l'API du plugin.

=cut

sub opac_js {
    my ($self) = @_;
    return $self->_js('opac');
}

sub intranet_js {
    my ($self) = @_;
    return $self->_js('intranet');
}

sub _js {
    my ( $self, $interface ) = @_;
    return '' unless $self->uses_elasticsearch;
    my $config = encode_json(
        {
            interface => $interface,
            api       => '/api/v1/contrib/' . $self->api_namespace . '/excerpts',
            field     => $FIELD,
            excerpts  => $self->conf( $interface . '_excerpts' ) ? JSON::true : JSON::false,
        }
    );
    my $js = $self->mbf_read('js/fulltext.js');
    return "<script>window.KohaFullText = $config;\n$js</script>";
}

sub api_namespace {
    return 'fulltext';
}

sub api_routes {
    my ( $self, $args ) = @_;
    return decode_json( $self->mbf_read('api/openapi.json') );
}

=head3 template_include_paths

Permet à la page des tâches de fond de trouver
background_jobs/plugin_fulltext_extract.inc.

=cut

sub template_include_paths {
    my ( $self, $args ) = @_;
    return [ $self->mbf_path('inc') ];
}

=head2 Configuration

=cut

sub configure {
    my ( $self, $args ) = @_;
    my $cgi = $self->cgi;

    my @messages;
    if ( ( $cgi->param('op') // '' ) eq 'cud-save' ) {
        my %data;
        for my $key (@CONFIG_KEYS) {
            my $value = $cgi->param($key);
            $value = 0 if !defined $value && $key =~ /_excerpts$|^retry_errors$|^keyword_search$/;    # cases décochées
            $data{$key} = $value // '';
        }
        $self->store_data( \%data );
        push @messages, { type => 'message', code => 'saved' };
        if ( $self->uses_elasticsearch ) {
            try {
                $self->keyword->sync( { force => 1 } );
                $self->es->ensure_mapping( { force_settings => 1 } );
            } catch {
                push @messages, { type => 'alert', code => 'es_error', detail => "$_" };
            };
        }
    }

    my $template = $self->get_template( { file => 'templates/configure.tt' } );
    $template->param(
        conf     => { map { $_ => $self->conf($_) } @CONFIG_KEYS },
        messages => \@messages,
        status   => $self->status,
    );
    $self->output_html( $template->output() );
    return;
}

=head2 Outil

Page « Outils > Outils des plugins » : état de l'index et des documents,
relance des extractions.

=cut

sub tool {
    my ( $self, $args ) = @_;
    my $cgi  = $self->cgi;
    my $docs = $self->documents;
    my $op   = $cgi->param('op') // '';

    my @messages;
    if ( $op eq 'cud-retry' ) {
        my @ids = grep { /^\d+$/ } $cgi->multi_param('id');
        $docs->set_status( $_, 'pending' ) for @ids;
        push @messages, { type => 'message', code => 'queued', count => scalar @ids };
    } elsif ( $op eq 'cud-retry-errors' ) {
        my $count = $docs->set_status_where( { status => 'error' }, 'pending' );
        push @messages, { type => 'message', code => 'queued', count => $count };
    } elsif ( $op eq 'cud-retry-all' ) {
        my $count = $docs->set_status_where( {}, 'pending' );
        push @messages, { type => 'message', code => 'queued', count => $count };
    } elsif ( $op eq 'cud-scan' ) {
        my $count = $docs->scan_catalog;
        push @messages, { type => 'message', code => 'scanned', count => $count };
    } elsif ( $op eq 'cud-mapping' ) {
        try {
            $self->keyword->sync( { force => 1 } );
            $self->es->ensure_mapping( { force_settings => 1 } );
            push @messages, { type => 'message', code => 'mapping_ok' };
        } catch {
            push @messages, { type => 'alert', code => 'es_error', detail => "$_" };
        };
    }

    my $job_id;
    if ( $op =~ /^cud-(retry|retry-errors|retry-all|scan)$/ && $docs->count_by_status('pending') ) {
        $job_id = $self->schedule_extraction;
    }

    my $filter = $cgi->param('status') // '';
    $filter = '' unless $filter =~ /^(pending|ok|empty|error)$/;
    my $page = $cgi->param('page') // 1;
    $page = 1 unless $page =~ /^\d+$/ && $page > 0;
    my $page_size = 50;
    my $total     = $docs->count_by_status($filter);

    my $template = $self->get_template( { file => 'templates/tool.tt' } );
    $template->param(
        messages  => \@messages,
        status    => $self->status,
        counts    => $docs->counts,
        filter    => $filter,
        page      => $page,
        pages     => int( ( $total + $page_size - 1 ) / $page_size ) || 1,
        total     => $total,
        documents => $docs->list( { status => $filter, page => $page, page_size => $page_size } ),
        job_id    => $job_id,
        jobs      => [
            Koha::BackgroundJobs->search(
                { type     => $self->job_type },
                { order_by => { -desc => 'id' }, rows => 5 }
            )->as_list
        ],
    );
    $self->output_html( $template->output() );
    return;
}

=head3 status

État de l'installation, affiché dans la configuration et dans l'outil.

=cut

sub status {
    my ($self) = @_;
    my %status = (
        search_engine => C4::Context->preference('SearchEngine'),
        pdftotext     => Koha::Plugin::FullText::Extractor->pdftotext_path ? 1 : 0,
    );
    return \%status unless $self->uses_elasticsearch;
    try {
        $status{es_attachment} = $self->es->has_attachment_processor ? 1 : 0;
        $status{mapping}       = $self->es->mapping_status;
        $status{method}        = $self->extractor->method;
        $status{keyword}       = $self->keyword->status;
    } catch {
        $status{es_error} = "$_";
    };
    return \%status;
}

1;
