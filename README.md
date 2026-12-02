# koha-plugin-fulltext

Extension **Recherche plein texte** pour le SIGB Koha (Elasticsearch).

Elle indexe le texte des documents liés aux notices (URL en 856 $u, ou fichiers téléversés dans Koha) dans un champ Elasticsearch `full_text`. Elle ajoute un index « Plein texte » aux menus de recherche et affiche des extraits du texte, avec les termes trouvés mis en évidence, sous chaque notice des résultats.

Aucun serveur Tika à installer.

## Fonctionnement

| Partie | Mécanisme |
|---|---|
| Indexation | Hook `elasticsearch_to_document` : ajoute au document ES le texte déjà extrait (cache en base de données). |
| Champ `full_text` | Créé par le plugin dans l'index des notices (hook `before_index_action`), avec l'analyseur français de Koha (`analyzer_standard`). |
| Extraction | Tâche de fond du plugin (`background_tasks`), lancée dès qu'un document inconnu apparaît dans une notice. Elle réindexe ensuite les notices liées. |
| Recherche | Recherche par mot-clé (voir plus bas) et index `full_text`, ajouté par JavaScript aux menus `idx` (bandeau de l'OPAC, recherches avancées). |
| Extraits | Route d'API `GET /api/v1/contrib/fulltext/excerpts` (requête `highlight` limitée aux notices de la page), appelée par JavaScript sur la page de résultats. |
| Entretien | Hook `cronjob_nightly` : revérifie les URL externes, réessaie les erreurs, nettoie les documents orphelins. |

### Extraction du texte

- **Elasticsearch** (recommandé) : processeur `attachment` d'Elasticsearch, qui intègre Tika. Module intégré depuis ES 8.4 ; en ES 7.x et OpenSearch, installer le plugin `ingest-attachment`. Lit PDF, Word, ODT, RTF, PowerPoint, EPUB, etc.
- **Locale** : `pdftotext` (paquet `poppler-utils`) pour les PDF. HTML et texte brut sont toujours traités par le plugin lui-même.
- **Automatique** (défaut) : Elasticsearch si le processeur `attachment` est disponible, sinon locale.

Les fichiers téléversés dans Koha (Outils › Téléversement, URL `opac-retrieve-file.pl?id=…`) sont lus directement sur le disque. Seuls les fichiers **publics** sont indexés.

## Recherche par mot-clé

La recherche par mot-clé de Koha n'interroge que les champs que retourne `_search_fields` (`Koha/SearchEngine/Elasticsearch/QueryBuilder.pm`). Le plugin y fait entrer `full_text` de l'une de deux façons :

- **hook** : si Koha offre le hook `elasticsearch_search_fields` (patch proposé à la communauté), le plugin y répond avec `full_text`. Rien n'est déclaré dans les correspondances de Koha, et le champ garde la définition simple créée par le plugin.
- **declared** (Koha sans le hook) : le plugin déclare `full_text` comme champ de recherche de Koha, relié à une correspondance MARC fictive `999$Z`. Koha ajoute alors ses sous-champs (`phrase`, `autocomplete`, `raw`, `ci_raw`) à la prochaine reconstruction de l'index ; le texte est donc envoyé en morceaux, pour respecter la limite de Lucene (32 766 octets par terme), et `raw`/`ci_raw` reçoivent `ignore_above`.

La case « Inclure le texte intégral dans la recherche par mot-clé » de la configuration désactive l'inclusion ; `full_text` reste alors interrogeable par l'index « Plein texte ». Le poids dans le classement se règle aussi dans la configuration.

## Installation

1. Installer le fichier `.kpz` (Administration › Plugins).
2. **Redémarrer les deux serveurs de tâches de fond** : `koha-worker` (file par défaut, où roule l'extraction du plugin) et `es_indexer_daemon` (file `elastic_index`). Sur une installation par paquets : `koha-worker --restart` et `koha-es-indexer --restart`, plus `koha-plack --restart` si Plack est utilisé. Ces processus gardent en mémoire la liste des plugins actifs (`Koha::Plugins::Loader`, cache `Koha::Cache::Memory::Lite`) et ne la relisent jamais. Un `koha-worker` démarré avant l'installation exécute quand même la tâche d'extraction du plugin, car Koha cherche les classes des tâches directement dans la base, mais la réindexation qu'elle lance n'appelle pas le hook `elasticsearch_to_document` : le texte n'arrive pas dans Elasticsearch, sans aucune erreur. Faire de même après chaque mise à jour du plugin.
3. Ouvrir la configuration du plugin : vérifier l'état (champ `full_text`, méthode d'extraction).
4. Ouvrir l'outil du plugin (Outils › Outils des plugins) et cliquer **Analyser le catalogue** : le plugin repère toutes les notices qui ont une URL et lance l'extraction en tâche de fond.
5. Vérifier que `misc/cronjobs/plugins_nightly.pl` est dans la crontab de l'instance.

Le serveur `koha-worker` doit tourner (il est déjà nécessaire pour l'indexation Elasticsearch).

## Configuration

| Paramètre | Défaut | Rôle |
|---|---|---|
| Méthode d'extraction | Automatique | Voir plus haut. |
| Taille maximale du texte | 5 000 000 caractères | Au-delà, le texte est tronqué. Le plugin ajuste aussi `index.highlight.max_analyzed_offset`, sans quoi les extraits échouent au-delà de 1 000 000 caractères. |
| Taille maximale d'un fichier | 50 Mo | |
| Délai de téléchargement | 30 s | |
| Champ des URL | 856 $u | |
| Revérifier les URL externes | 30 jours | Par ETag / Last-Modified. 0 = jamais. |
| Réessayer les erreurs | oui | Chaque nuit. |
| Inclure dans la recherche par mot-clé | oui | Voir « Recherche par mot-clé ». |
| Poids dans le classement | (vide) | Poids du champ dans la recherche par mot-clé. |
| Extraits OPAC / intranet | oui | |

## Notes

- **Reconstruction de l'index** (`rebuild_elasticsearch.pl -d`) : le champ est recréé automatiquement avant le premier envoi de notices. Le texte vient du cache, donc rien n'est retéléchargé.
- **Masquage à l'OPAC** : la route des extraits applique `OpacSuppression`, sauf pour le personnel connecté.
- **PDF numérisés sans couche texte** : ils apparaissent comme « Sans texte » ; il n'y a pas de reconnaissance de caractères (OCR).
- **Désinstallation** : les tables du plugin et la déclaration de `full_text` dans les correspondances de Koha sont supprimées. Le champ `full_text` reste dans l'index jusqu'à la prochaine reconstruction.

## Tests

Les tests se lancent depuis le dépôt du plugin, avec le code de Koha dans `PERL5LIB` et `KOHA_CONF` qui pointe vers une instance de développement (koha-testing-docker ou autre) :

```
export PERL5LIB=/chemin/vers/koha:/chemin/vers/koha/lib:.
prove -r t/
```

- `t/*.t` : sans base de données ni Elasticsearch (chargement, métadonnées, spécification d'API, extraction, client Elasticsearch simulé).
- `t/db_dependent/*.t` : avec la base de données. Ils utilisent la sous-classe `Koha::Plugin::FullTextTest` (`t/lib`), qui a ses propres tables (`koha_plugin_fulltexttest_*`) et ses propres données de configuration : un plugin FullText déjà installé n'est jamais touché. Chaque test travaille dans une transaction annulée, sauf `15-lifecycle.t`, qui crée et supprime les tables de la sous-classe. Elasticsearch, le téléchargement et l'indexation sont simulés.

Les tests de la base modifient temporairement les correspondances de recherche de Koha (champ `full_text`) dans une transaction annulée à la fin.

