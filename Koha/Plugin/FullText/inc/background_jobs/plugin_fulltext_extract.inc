[%# Affichage de la tâche d'extraction dans Administration > Tâches %]
[% SET fr = lang.match('^fr') %]
[% SET report = job.decoded_data.report %]
[% SET messages = job.decoded_data.messages %]

[% BLOCK report %]
    [% IF job.status == 'finished' && report %]
        <div class="alert alert-info">
            [% IF fr %]
                [% report.total | html %]
                documents traités : [% report.ok | html %] extraits, [% report.empty | html %] sans texte, [% report.error | html %] en erreur. [% report.reindexed | html %] notices réindexées.
            [% ELSE %]
                [% report.total | html %]
                documents processed: [% report.ok | html %] extracted, [% report.empty | html %] without text, [% report.error | html %] in error. [% report.reindexed | html %] records reindexed.
            [% END %]
        </div>
    [% ELSIF job.status == 'cancelled' %]
        <div class="alert alert-warning">[% IF fr %]Tâche annulée.[% ELSE %]Job cancelled.[% END %]</div>
    [% END %]
[% END %]

[% BLOCK detail %]
    [% IF messages.size %]
        <table>
            <thead
                ><tr><th>URL</th><th>[% IF fr %]Erreur[% ELSE %]Error[% END %]</th></tr></thead
            >
            <tbody>
                [% FOREACH m IN messages %]
                    <tr><td style="word-break: break-all;">[% m.url | html %]</td><td>[% m.error | html %]</td></tr>
                [% END %]
            </tbody>
        </table>
    [% END %]
[% END %]

[% BLOCK js %]
[% END %]
