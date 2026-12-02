package Koha::Plugin::FullText::Documents;

# Cache des documents et de leur texte extrait.
#
# Table <prefix>_documents        : un document par URL (texte extrait, état)
# Table <prefix>_biblio_documents : liens notice <-> document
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
use Encode      qw( encode_utf8 );

use C4::Context;

# États possibles d'un document
#   pending : à extraire (une tâche de fond s'en occupe)
#   ok      : texte extrait, indexé avec la notice
#   empty   : document lu, mais sans texte (ex. PDF numérisé sans OCR)
#   error   : téléchargement ou extraction en erreur
our @STATUSES = qw( pending ok empty error );

sub new {
    my ( $class, $args ) = @_;
    my $plugin = $args->{plugin};
    return bless {
        plugin => $plugin,
        docs   => $plugin->get_qualified_table_name('documents'),
        links  => $plugin->get_qualified_table_name('biblio_documents'),
    }, $class;
}

sub dbh { return C4::Context->dbh }

sub create_tables {
    my ($self) = @_;
    my ( $docs, $links ) = @$self{qw( docs links )};
    $self->dbh->do(<<"SQL");
CREATE TABLE IF NOT EXISTS `$docs` (
    `id`            INT(11)      NOT NULL AUTO_INCREMENT,
    `url_hash`      CHAR(40)     NOT NULL COMMENT 'SHA-1 de l''URL',
    `url`           TEXT         NOT NULL,
    `upload_hash`   VARCHAR(40)  DEFAULT NULL COMMENT 'uploaded_files.hashvalue si fichier téléversé dans Koha',
    `status`        VARCHAR(16)  NOT NULL DEFAULT 'pending',
    `error`         TEXT         DEFAULT NULL,
    `content_type`  VARCHAR(255) DEFAULT NULL,
    `etag`          VARCHAR(255) DEFAULT NULL,
    `last_modified` VARCHAR(64)  DEFAULT NULL,
    `content_sha1`  CHAR(40)     DEFAULT NULL,
    `text`          LONGTEXT     DEFAULT NULL,
    `text_length`   INT(11)      NOT NULL DEFAULT 0,
    `extracted_on`  DATETIME     DEFAULT NULL,
    `checked_on`    DATETIME     DEFAULT NULL,
    PRIMARY KEY (`id`),
    UNIQUE KEY `url_hash` (`url_hash`),
    KEY `status` (`status`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
SQL
    $self->dbh->do(<<"SQL");
CREATE TABLE IF NOT EXISTS `$links` (
    `biblionumber` INT(11) NOT NULL,
    `document_id`  INT(11) NOT NULL,
    PRIMARY KEY (`biblionumber`, `document_id`),
    KEY `document_id` (`document_id`),
    CONSTRAINT `${links}_fk_document` FOREIGN KEY (`document_id`) REFERENCES `$docs` (`id`) ON DELETE CASCADE
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci
SQL
    return;
}

sub drop_tables {
    my ($self) = @_;
    $self->dbh->do("DROP TABLE IF EXISTS `$self->{links}`");
    $self->dbh->do("DROP TABLE IF EXISTS `$self->{docs}`");
    return;
}

sub url_hash {
    my ( $class, $url ) = @_;
    return sha1_hex( encode_utf8($url) );
}

=encoding utf8

=head1 NAME

Koha::Plugin::FullText::Documents - Cache des documents et de leur texte extrait

=head1 API

=head2 Methods

=head3 upload_hash_from_url

Reconnaît les fichiers téléversés dans Koha (Outils > Téléversement) :
.../opac-retrieve-file.pl?id=<hashvalue>

=cut

sub upload_hash_from_url {
    my ( $class, $url ) = @_;
    return $1 if $url =~ m{/opac-retrieve-file\.pl\?(?:[^#]*&)?id=([0-9a-f]+)}i;

    # undef explicite : la valeur sert de paramètre SQL, une liste vide
    # décalerait les paramètres.
    return undef;    ## no critic (ProhibitExplicitReturnUndef)
}

=head3 link_biblio( $biblionumber, \@urls )

Remplace les liens de la notice par les URL données, crée les documents
inconnus (état pending). Retourne :
  ready       => [ documents prêts { id, text } ]
  new_pending => vrai si au moins un document lié est en attente

=cut

sub link_biblio {
    my ( $self, $biblionumber, $urls ) = @_;
    my $dbh = $self->dbh;
    my ( $docs, $links ) = @$self{qw( docs links )};

    my %by_hash = map { $self->url_hash($_) => $_ } @$urls;

    my @ids;
    my $pending = 0;
    my @ready;
    if (%by_hash) {
        my @hashes = keys %by_hash;
        my $in     = join ',', ('?') x @hashes;
        my $rows   = $dbh->selectall_arrayref(
            "SELECT id, url_hash, status FROM `$docs` WHERE url_hash IN ($in)",
            { Slice => {} }, @hashes
        );
        my %known = map { $_->{url_hash} => $_ } @$rows;

        for my $hash (@hashes) {
            next if $known{$hash};
            my $url = $by_hash{$hash};
            $dbh->do(
                "INSERT IGNORE INTO `$docs` (url_hash, url, upload_hash, status) VALUES (?, ?, ?, 'pending')",
                undef, $hash, $url, $self->upload_hash_from_url($url)
            );
            my ($id) = $dbh->selectrow_array( "SELECT id FROM `$docs` WHERE url_hash = ?", undef, $hash );
            $known{$hash} = { id => $id, url_hash => $hash, status => 'pending' };
        }

        for my $doc ( values %known ) {
            push @ids, $doc->{id};
            $pending = 1 if $doc->{status} eq 'pending';
        }

        my @ok_ids = map { $_->{id} } grep { $_->{status} eq 'ok' } values %known;
        if (@ok_ids) {
            my $in_ok = join ',', ('?') x @ok_ids;
            @ready = @{
                $dbh->selectall_arrayref(
                    "SELECT id, text FROM `$docs` WHERE id IN ($in_ok) ORDER BY id",
                    { Slice => {} }, @ok_ids
                )
            };
        }
    }

    my $current =
        $dbh->selectcol_arrayref( "SELECT document_id FROM `$links` WHERE biblionumber = ?", undef, $biblionumber );
    my $same = join( ',', sort { $a <=> $b } @$current ) eq join( ',', sort { $a <=> $b } @ids );
    unless ($same) {
        $dbh->do( "DELETE FROM `$links` WHERE biblionumber = ?", undef, $biblionumber );
        $dbh->do( "INSERT IGNORE INTO `$links` (biblionumber, document_id) VALUES (?, ?)", undef, $biblionumber, $_ )
            for @ids;
    }

    return { ready => \@ready, new_pending => $pending };
}

=head3 scan_catalog

Parcourt toutes les notices qui ont une URL dans le champ configuré et crée
les documents et liens manquants. Retourne le nombre de notices traitées.

=cut

sub scan_catalog {
    my ($self) = @_;
    my $plugin = $self->{plugin};
    my $tag    = $plugin->conf('url_tag');
    my $code   = $plugin->conf('url_subfield');
    return 0 unless $tag =~ /^\d{3}$/ && $code =~ /^[0-9a-z]$/i;

    my $sth = $self->dbh->prepare(
        qq{SELECT biblionumber, ExtractValue(metadata, '//datafield[\@tag="$tag"]/subfield[\@code="$code"]')
           FROM biblio_metadata
           WHERE format = 'marcxml' AND metadata LIKE ?}
    );
    $sth->execute(qq{%tag="$tag"%});

    my $count = 0;
    while ( my ( $biblionumber, $values ) = $sth->fetchrow_array ) {

        # ExtractValue sépare les occurrences par des espaces
        my @urls = grep { m{^https?://}i } split /\s+/, ( $values // '' );
        next unless @urls;
        $self->link_biblio( $biblionumber, \@urls );
        $count++;
    }
    return $count;
}

sub count_by_status {
    my ( $self, $status ) = @_;
    my ($count) =
          $status
        ? $self->dbh->selectrow_array( "SELECT COUNT(*) FROM `$self->{docs}` WHERE status = ?", undef, $status )
        : $self->dbh->selectrow_array("SELECT COUNT(*) FROM `$self->{docs}`");
    return $count // 0;
}

sub counts {
    my ($self) = @_;
    my %counts = map { $_ => 0 } @STATUSES;
    my $rows   = $self->dbh->selectall_arrayref("SELECT status, COUNT(*) FROM `$self->{docs}` GROUP BY status");
    $counts{ $_->[0] } = $_->[1] for @$rows;
    $counts{total} = 0;
    $counts{total} += $counts{$_} for @STATUSES;
    return \%counts;
}

sub list {
    my ( $self, $args ) = @_;
    my $page_size = $args->{page_size} || 50;
    my $offset    = ( ( $args->{page} || 1 ) - 1 ) * $page_size;
    my @bind;
    my $where = '';
    if ( $args->{status} ) {
        $where = 'WHERE d.status = ?';
        push @bind, $args->{status};
    }
    return $self->dbh->selectall_arrayref(
        qq{SELECT d.id, d.url, d.upload_hash, d.status, d.error, d.content_type, d.text_length,
                  d.extracted_on, d.checked_on,
                  COALESCE(l.biblios, 0) AS biblios, l.biblionumber
           FROM `$self->{docs}` d
           LEFT JOIN (
               SELECT document_id, COUNT(*) AS biblios, MIN(biblionumber) AS biblionumber
               FROM `$self->{links}`
               GROUP BY document_id
           ) l ON l.document_id = d.id
           $where
           ORDER BY d.id DESC
           LIMIT ? OFFSET ?},
        { Slice => {} }, @bind, $page_size, $offset
    );
}

sub next_pending {
    my ( $self, $limit ) = @_;
    return $self->dbh->selectall_arrayref(
        "SELECT id, url, upload_hash, status, etag, last_modified, content_sha1 FROM `$self->{docs}` WHERE status = 'pending' ORDER BY id LIMIT ?",
        { Slice => {} }, $limit || 20
    );
}

sub set_status {
    my ( $self, $id, $status ) = @_;
    return $self->dbh->do(
        "UPDATE `$self->{docs}` SET status = ?, error = NULL WHERE id = ?",
        undef, $status, $id
    );
}

=head3 set_status_where( { status => 'error' } | {}, $new_status )

Retourne le nombre de documents modifiés.

=cut

sub set_status_where {
    my ( $self, $where, $status ) = @_;
    my $sql  = "UPDATE `$self->{docs}` SET status = ?, error = NULL";
    my @bind = ($status);
    if ( $where->{status} ) {
        $sql .= " WHERE status = ?";
        push @bind, $where->{status};
    }
    my $rows = $self->dbh->do( $sql, undef, @bind );
    return $rows eq '0E0' ? 0 : $rows;
}

sub save_result {
    my ( $self, $id, $result ) = @_;
    my $text = $result->{text};
    return $self->dbh->do(
        qq{UPDATE `$self->{docs}`
           SET status = ?, error = ?, text = ?, text_length = ?, content_type = ?,
               etag = ?, last_modified = ?, content_sha1 = ?,
               extracted_on = NOW(), checked_on = NOW()
           WHERE id = ?},
        undef,
        $result->{status}, $result->{error}, $text, ( defined $text ? length $text : 0 ), $result->{content_type},
        $result->{etag},   $result->{last_modified}, $result->{content_sha1},
        $id
    );
}

sub touch_checked {
    my ( $self, $id ) = @_;
    return $self->dbh->do( "UPDATE `$self->{docs}` SET checked_on = NOW() WHERE id = ?", undef, $id );
}

=head3 due_for_recheck( $days )

URL externes déjà extraites dont la dernière vérification date de plus de $days jours.
Les fichiers téléversés dans Koha ne changent pas (leur URL contient leur hash).

=cut

sub due_for_recheck {
    my ( $self, $days ) = @_;
    $days = 30 unless defined $days && $days =~ /^\d+$/;
    return [] unless $days;
    return $self->dbh->selectall_arrayref(
        qq{SELECT id, url, upload_hash, etag, last_modified, content_sha1
           FROM `$self->{docs}`
           WHERE status IN ('ok', 'empty') AND upload_hash IS NULL
             AND ( checked_on IS NULL OR checked_on < NOW() - INTERVAL ? DAY )},
        { Slice => {} }, $days
    );
}

sub biblionumbers_for {
    my ( $self, @ids ) = @_;
    return [] unless @ids;
    my $in = join ',', ('?') x @ids;
    return $self->dbh->selectcol_arrayref(
        "SELECT DISTINCT biblionumber FROM `$self->{links}` WHERE document_id IN ($in)",
        undef, @ids
    );
}

=head3 delete_orphans

Enlève les liens vers des notices supprimées, puis les documents qui ne sont
plus liés à aucune notice.

=cut

sub delete_orphans {
    my ($self) = @_;
    my $dbh = $self->dbh;
    $dbh->do(
        qq{DELETE l FROM `$self->{links}` l
           LEFT JOIN biblio b ON b.biblionumber = l.biblionumber
           WHERE b.biblionumber IS NULL}
    );
    $dbh->do(
        qq{DELETE d FROM `$self->{docs}` d
           LEFT JOIN `$self->{links}` l ON l.document_id = d.id
           WHERE l.document_id IS NULL}
    );
    return;
}

1;
