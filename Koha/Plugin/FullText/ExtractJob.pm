package Koha::Plugin::FullText::ExtractJob;

# Tâche de fond : extrait le texte de tous les documents en attente, puis
# relance l'indexation Elasticsearch des notices liées.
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

use Try::Tiny;

use Koha::BackgroundJobs;
use Koha::Cache::Memory::Lite;
use Koha::SearchEngine;
use Koha::SearchEngine::Indexer;

use base 'Koha::BackgroundJob';

our $BATCH_SIZE   = 20;
our $MAX_MESSAGES = 100;

sub job_type {
    return 'plugin_fulltext_extract';
}

sub process {
    my ( $self, $args ) = @_;

    # koha-worker garde en mémoire la liste des plugins actifs qu'il a lue au
    # démarrage (Koha::Plugins::Loader) et ne la relit jamais. S'il a démarré
    # avant l'installation du plugin, il trouve quand même cette tâche (Koha
    # cherche les classes des tâches dans la base), mais la réindexation
    # n'appellerait pas le hook elasticsearch_to_document : le texte serait
    # retiré de l'index au lieu d'y être ajouté. La tâche roule dans un
    # processus enfant : vider la liste ici n'a pas d'effet sur le serveur.
    Koha::Cache::Memory::Lite->clear_from_cache('enabled_plugins');

    require Koha::Plugin::FullText;
    my $plugin    = Koha::Plugin::FullText->new;
    my $docs      = $plugin->documents;
    my $extractor = $plugin->extractor;
    my $indexer   = Koha::SearchEngine::Indexer->new( { index => $Koha::SearchEngine::BIBLIOS_INDEX } );

    $self->start;
    my $pending = $docs->count_by_status('pending');
    $self->size( $pending || 1 )->store;

    my %report = ( total => 0, ok => 0, empty => 0, error => 0, reindexed => 0, method => $extractor->method );
    my @messages;

BATCH:
    while ( my @batch = @{ $docs->next_pending($BATCH_SIZE) } ) {
        my @done;
        for my $doc (@batch) {
            last BATCH if $self->_is_cancelled;

            my $result = $extractor->extract($doc);
            try {
                $docs->save_result( $doc->{id}, $result );
            } catch {
                $result = { status => 'error', error => "Enregistrement impossible : $_" };
                $docs->save_result( $doc->{id}, $result );
            };
            push @done, $doc->{id};

            $report{total}++;
            $report{ $result->{status} }++;
            if ( $result->{status} eq 'error' && @messages < $MAX_MESSAGES ) {
                push @messages,
                    { type => 'error', code => 'extraction', url => $doc->{url}, error => $result->{error} };
            }

            $self->size( $self->size + 1 )->store
                if $self->progress >= $self->size;    # documents ajoutés en cours de route
            $self->step;
        }

        # Les notices liées sont réindexées : ajout du texte (ok) ou retrait (empty, error).
        # update_index indexe tout de suite, dans cette tâche. index_records, lui,
        # mettrait seulement une tâche en file pour es_indexer_daemon : le texte
        # n'arriverait jamais dans l'index si ce démon ne tourne pas.
        my $biblionumbers = $docs->biblionumbers_for(@done);
        if (@$biblionumbers) {
            try {
                $indexer->update_index($biblionumbers);
                $report{reindexed} += @$biblionumbers;
            } catch {
                push @messages, { type => 'error', code => 'reindex', error => "$_" } if @messages < $MAX_MESSAGES;
            };
        }
    }

    my $data = $self->decoded_data // {};
    $data->{report}   = \%report;
    $data->{messages} = \@messages;
    $self->finish($data);
    return;
}

sub _is_cancelled {
    my ($self) = @_;
    my $job = Koha::BackgroundJobs->find( $self->id );
    return $job && $job->status eq 'cancelled';
}

1;

__END__

=encoding utf8

=head1 NAME

Koha::Plugin::FullText::ExtractJob - Tâche de fond d'extraction du texte

=cut
