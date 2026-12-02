[%# État de l'installation : moteur, extraction, champ full_text. Variables : status, T, CLASS, METHOD %]
<fieldset class="rows">
    <legend>[% T.state | html %]</legend>
    [% IF status.search_engine != 'Elasticsearch' %]
        <div class="alert alert-warning">[% T.not_es | html %]</div>
    [% ELSIF status.es_error %]
        <div class="alert alert-warning">[% T.es_error | html %] [% status.es_error | html %]</div>
    [% ELSE %]
        <ol>
            <li>
                <span class="label">[% T.method_used | html %] :</span>
                [% IF status.method == 'elasticsearch' %][% T.method_es | html %][% ELSE %][% T.method_local | html %][% END %]
            </li>
            <li>
                <span class="label">[% T.es_attachment | html %] :</span>
                [% IF status.es_attachment %]<span class="text-success">[% T.available | html %]</span>[% ELSE %][% T.unavailable | html %][% END %]
            </li>
            <li>
                <span class="label">[% T.pdftotext | html %] :</span>
                [% IF status.pdftotext %]<span class="text-success">[% T.available | html %]</span>[% ELSE %][% T.unavailable | html %][% END %]
            </li>
            <li>
                <span class="label">[% T.field | html %] :</span>
                [% IF status.mapping.ok %]
                    <span class="text-success">[% T.field_ok | html %]</span> ([% status.mapping.index | html %])
                [% ELSIF status.mapping.exists %]
                    <span class="text-danger">[% T.field_bad | html %]</span>
                [% ELSE %]
                    <span class="text-danger">[% T.field_missing | html %]</span>
                [% END %]
            </li>
            <li>
                <span class="label">[% T.highlight | html %] :</span>
                [% status.mapping.highlight_max | html %]
                [% UNLESS status.mapping.highlight_ok %]<span class="text-danger">&#9888;</span>[% END %]
            </li>
            <li>
                <span class="label">[% T.keyword | html %] :</span>
                [% SWITCH status.keyword.mode %]
                [% CASE 'hook' %]
                    [% T.kw_mode_hook | html %]
                [% CASE 'declared' %]
                    [% T.kw_mode_declared | html %]
                [% CASE %]
                    [% T.kw_mode_off | html %]
                [% END %]
                [% IF status.keyword.mode == 'declared' && !status.keyword.declaration.ours %]
                    <br /><span class="text-danger">&#9888; [% T.kw_not_declared | html %]</span>
                [% END %]
                [% IF status.keyword.declaration.foreign %]
                    <br /><span class="text-warning">&#9888; [% T.kw_foreign | html %]</span>
                [% END %]
            </li>
            [% IF status.mapping.subfields.size %]
                <li>
                    <span class="label">[% T.subfields | html %] :</span>
                    [% FOREACH sf IN status.mapping.subfields %]
                        [% sf | html %][% IF status.mapping.keyword_subfields.exists(sf) && !status.mapping.keyword_subfields.$sf %]
                            <span class="text-danger" title="[% T.ignore_above_missing | html %]">&#9888;</span>
                        [% END %][% ', ' | html UNLESS loop.last %]
                    [% END %]
                    [% IF status.keyword.mode != 'declared' %]<br /><span class="hint">[% T.subfields_rebuild | html %]</span>[% END %]
                </li>
            [% END %]
        </ol>
        [% SET keyword_fix = ( status.keyword.mode == 'declared' && !status.keyword.declaration.ours ) %]
        [% FOREACH sf IN status.mapping.keyword_subfields.keys %][% SET keyword_fix = 1 UNLESS status.mapping.keyword_subfields.$sf %][% END %]
        [% IF !( status.mapping.ok && status.mapping.highlight_ok ) || keyword_fix %]
            <form method="post">
                [% INCLUDE 'csrf-token.inc' %]
                <input type="hidden" name="class" value="[% CLASS | html %]" />
                <input type="hidden" name="method" value="tool" />
                <input type="hidden" name="op" value="cud-mapping" />
                <button type="submit" class="btn btn-default">[% T.fix_mapping | html %]</button>
            </form>
        [% END %]
    [% END %]
</fieldset>
