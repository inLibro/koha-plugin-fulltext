/* Plugin Recherche plein texte - InLibro
 *
 * 1. Ajoute l'index « Plein texte » aux menus de recherche (bandeau de l'OPAC,
 *    recherches avancées OPAC et intranet).
 * 2. Sur la page de résultats, demande les extraits du texte intégral à l'API
 *    du plugin et les affiche sous chaque notice.
 *
 * window.KohaFullText = { interface, api, field, excerpts } est défini par le plugin.
 */
(function () {
    "use strict";

    var C = window.KohaFullText;
    if (!C) return;

    var lang = (
        document.documentElement.getAttribute("lang") || ""
    ).toLowerCase();
    var L =
        lang.indexOf("fr") === 0
            ? {
                  option: "Plein texte (ressources en ligne)",
                  excerpt: "Extrait : ",
              }
            : { option: "Full text (online resources)", excerpt: "Excerpt: " };

    var HL_PRE = "\u0002";
    var HL_POST = "\u0003";

    var params = new URLSearchParams(window.location.search);

    function addIndexOption(select) {
        if (select.querySelector('option[value="' + C.field + '"]')) return;
        var option = document.createElement("option");
        option.value = C.field;
        option.textContent = L.option;
        select.appendChild(option);
    }

    function addIndexOptions() {
        var selects = document.querySelectorAll('select[name="idx"]');
        selects.forEach(addIndexOption);

        // Bandeau de l'OPAC : resélectionner l'index après une recherche plein texte.
        var masthead = document.getElementById("masthead_search");
        if (masthead && params.getAll("idx")[0] === C.field) {
            masthead.value = C.field;
        }
    }

    function resultBiblionumbers() {
        var numbers = [];
        if (C.interface === "opac") {
            document
                .querySelectorAll('div.title_summary[id^="title_summary_"]')
                .forEach(function (div) {
                    numbers.push(div.id.replace("title_summary_", ""));
                });
        } else {
            document
                .querySelectorAll('input.selection[name="biblionumber"]')
                .forEach(function (input) {
                    numbers.push(input.value);
                });
        }
        return numbers.filter(function (n) {
            return /^\d+$/.test(n);
        });
    }

    function excerptTarget(biblionumber) {
        if (C.interface === "opac") {
            return document.getElementById("title_summary_" + biblionumber);
        }
        var input = document.getElementById("bib" + biblionumber);
        var cell = input && input.closest("td");
        return cell && cell.nextElementSibling;
    }

    // Fragment avec marqueurs \u0002 ... \u0003 -> nœuds texte et <mark>, sans innerHTML.
    function renderFragment(fragment) {
        var span = document.createElement("span");
        span.className = "fulltext_fragment";
        var parts = fragment.split(HL_PRE);
        span.appendChild(
            document.createTextNode(parts[0].replace(HL_POST, ""))
        );
        for (var i = 1; i < parts.length; i++) {
            var end = parts[i].indexOf(HL_POST);
            var mark = document.createElement("mark");
            mark.textContent = end < 0 ? parts[i] : parts[i].substring(0, end);
            span.appendChild(mark);
            if (end >= 0) {
                span.appendChild(
                    document.createTextNode(parts[i].substring(end + 1))
                );
            }
        }
        return span;
    }

    function showExcerpt(biblionumber, fragments) {
        var target = excerptTarget(biblionumber);
        if (!target || !fragments || !fragments.length) return;
        if (target.querySelector(".fulltext_excerpt")) return;

        var block = document.createElement("span");
        block.className = "results_summary fulltext_excerpt";
        var label = document.createElement("span");
        label.className = "label";
        label.textContent = L.excerpt;
        block.appendChild(label);
        fragments.forEach(function (fragment, i) {
            if (i > 0) block.appendChild(document.createTextNode(" … "));
            block.appendChild(renderFragment(fragment));
        });

        var score = target.querySelector(".search_score");
        if (score) {
            target.insertBefore(block, score);
        } else {
            target.appendChild(block);
        }
    }

    function loadExcerpts() {
        if (!C.excerpts) return;
        var bodyId = document.body.id;
        if (
            !(C.interface === "opac"
                ? bodyId === "results"
                : bodyId === "catalog_results")
        )
            return;

        var query = params.getAll("q").join(" ").trim();
        var numbers = resultBiblionumbers();
        if (!query || !numbers.length) return;

        var qs = new URLSearchParams();
        qs.append("q", query);
        numbers.forEach(function (n) {
            qs.append("biblionumber", n);
        });

        fetch(C.api + "?" + qs.toString(), {
            credentials: "same-origin",
            headers: { Accept: "application/json" },
        })
            .then(function (response) {
                return response.ok ? response.json() : null;
            })
            .then(function (data) {
                if (!data || !data.excerpts) return;
                Object.keys(data.excerpts).forEach(function (biblionumber) {
                    showExcerpt(biblionumber, data.excerpts[biblionumber]);
                });
            })
            .catch(function () {
                /* les extraits sont un bonus : on ignore les erreurs */
            });
    }

    function init() {
        addIndexOptions();
        loadExcerpts();
    }

    if (document.readyState === "loading") {
        document.addEventListener("DOMContentLoaded", init);
    } else {
        init();
    }
})();
