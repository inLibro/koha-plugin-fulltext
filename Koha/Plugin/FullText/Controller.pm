package Koha::Plugin::FullText::Controller;

# GET /api/v1/contrib/fulltext/excerpts?q=...&biblionumber=1&biblionumber=2
#
# Extraits du texte intégral pour les notices affichées dans une page de
# résultats. Route publique (OPAC anonyme) : les règles de masquage de l'OPAC
# s'appliquent sauf pour le personnel connecté.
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

use Mojo::Base 'Mojolicious::Controller';
use Try::Tiny;

use C4::Auth qw( haspermission );
use Koha::Logger;
use Koha::Plugin::FullText;

our $MAX_BIBLIOS = 100;
our $MAX_QUERY   = 1000;

sub excerpts {
    my $c = shift->openapi->valid_input or return;

    my $query         = $c->param('q') // '';
    my @biblionumbers = grep { /^\d+$/ } @{ $c->every_param('biblionumber') };
    @biblionumbers = @biblionumbers[ 0 .. $MAX_BIBLIOS - 1 ] if @biblionumbers > $MAX_BIBLIOS;
    $query         = substr( $query, 0, $MAX_QUERY );

    # Les syntaxes d'index de Koha (ti:, su,phr:, ...) ne servent à rien ici.
    $query =~ s/\b[\w-]+(?:,[\w-]+)*://g;
    $query =~ s/^\s+|\s+$//g;

    return $c->render( status => 200, openapi => { excerpts => {} } )
        unless length $query && @biblionumbers;

    my $plugin = Koha::Plugin::FullText->new;
    my $staff  = _is_staff( $c->stash('koha.user') );
    my $conf   = $staff ? 'intranet_excerpts' : 'opac_excerpts';
    return $c->render( status => 200, openapi => { excerpts => {} } ) unless $plugin->conf($conf);

    return try {
        my $excerpts = $plugin->es->excerpts(
            {
                query         => $query,
                biblionumbers => \@biblionumbers,
                opac          => $staff ? 0 : 1,
            }
        );
        $c->render( status => 200, openapi => { excerpts => $excerpts } );
    } catch {
        Koha::Logger->get->warn("FullText: erreur des extraits : $_");
        $c->render( status => 500, openapi => { error => 'Erreur Elasticsearch' } );
    };
}

sub _is_staff {
    my ($patron) = @_;
    return 0 unless $patron;
    return haspermission( $patron->userid, { catalogue => 1 } ) ? 1 : 0;
}

1;

__END__

=encoding utf8

=head1 NAME

Koha::Plugin::FullText::Controller - Route d'API des extraits de texte

=cut
