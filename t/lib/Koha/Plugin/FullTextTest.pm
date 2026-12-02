package Koha::Plugin::FullTextTest;

# Sous-classe du plugin pour les tests : Koha nomme les tables et les données
# d'un plugin d'après sa classe, donc les tests travaillent dans leurs propres
# tables (koha_plugin_fulltexttest_*) et ne touchent jamais à celles d'un
# plugin FullText déjà installé.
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

use Cwd            qw( abs_path );
use File::Basename qw( dirname );

use C4::Context;
use Koha::Database;

use base qw(Koha::Plugin::FullText);

# Dossier des fichiers du vrai plugin (openapi.json, gabarits, js).
my $BUNDLE = abs_path( dirname(__FILE__) . '/../../../../Koha/Plugin/FullText' );

sub mbf_dir { return $BUNDLE }

=encoding utf8

=head1 NAME

Koha::Plugin::FullTextTest - Instance du plugin FullText isolée pour les tests

=head1 API

=head2 Class methods

=head3 instance

Retourne une instance installée. Les tables sont toujours (re)créées, même
si un test précédent interrompu les a supprimées sans effacer la marque
d'installation. Le DDL valide toute transaction ouverte : appeler avant
txn_begin.

=cut

sub instance {
    my ($class) = @_;
    my $self = $class->new( { enable_plugins => 1 } );
    $self->documents->create_tables;
    return $self;
}

=head3 cleanup

Supprime les tables et les données de la sous-classe de test.

=cut

sub cleanup {
    my ($class) = @_;

    # Un test qui meurt dans une transaction : l'annuler d'abord, sinon la
    # suppression des données serait annulée à la sortie du processus.
    my $storage = Koha::Database->schema->storage;
    while ( $storage->transaction_depth > 0 ) {
        eval { $storage->txn_rollback; 1 } or last;
    }

    my $self = $class->instance;
    $self->documents->drop_tables;
    C4::Context->dbh->do( 'DELETE FROM plugin_data WHERE plugin_class = ?', undef, $class );
    return;
}

1;
