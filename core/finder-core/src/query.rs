use crate::indexer;
use anyhow::{Context, Result};
use globset::{GlobBuilder, GlobMatcher};
use regex::escape;
use std::cmp::Ordering;
use std::collections::BTreeSet;
use tantivy::collector::TopDocs;
use tantivy::query::{
    AllQuery, BooleanQuery, BoostQuery, ConstScoreQuery, Occur, Query, QueryParser,
    QueryParserError, RegexQuery, TermSetQuery,
};
use tantivy::query_grammar::{self, Delimiter, UserInputAst, UserInputLeaf};
use tantivy::schema::{Field, TantivyDocument, Value};
use tantivy::Order;
use tantivy::Term;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum SearchDomain {
    Name,
    Content,
    #[default]
    Both,
}

/// How results are ranked. Date sorts rank every matching document by that date (newest first
/// unless `SearchQuery::ascending`) before the limit applies; documents without the date come last
/// in both directions. They compute no relevance score (hits carry 0.0).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum SearchSort {
    #[default]
    Relevance,
    Modified,
    Created,
    Added,
}

#[derive(Debug, Clone)]
pub struct SearchQuery {
    pub term: String,
    pub search_in: SearchDomain,
    /// Applied to the hits after the limit, so it can return fewer than `limit` (the app does
    /// not use it).
    pub path_glob: Option<String>,
    /// When non-empty, only documents under one of these folders are ranked and returned. The
    /// filter is part of the query, so `limit` counts eligible documents only.
    pub roots: Vec<String>,
    /// When non-empty, only files with one of these extensions (ASCII letters and digits, any case)
    /// are ranked and returned; part of the query like `roots`. With an empty `term` every such file
    /// matches. Relevance has nothing to rank then, or when the words only exclude, and becomes
    /// newest modified first.
    pub extensions: Vec<String>,
    pub limit: usize,
    pub sort: SearchSort,
    /// Oldest first for date sorts; ignored for relevance.
    pub ascending: bool,
}

impl Default for SearchQuery {
    fn default() -> Self {
        SearchQuery {
            term: String::new(),
            search_in: SearchDomain::Both,
            path_glob: None,
            roots: Vec::new(),
            extensions: Vec::new(),
            limit: 50,
            sort: SearchSort::Relevance,
            ascending: false,
        }
    }
}

#[derive(Debug, Clone, Default)]
pub struct SearchHit {
    pub path: String,
    pub name: String,
    pub score: f32,
    pub modified_at: Option<i64>,
    pub created_at: Option<i64>,
    pub added_at: Option<i64>,
    pub size: Option<u64>,
}

pub fn search(mut query: SearchQuery) -> Result<Vec<SearchHit>> {
    let types_only = query.term.trim().is_empty();
    if types_only && query.extensions.is_empty() {
        return Ok(Vec::new());
    }

    let (index, reader, fields) = indexer::snapshot().context("index not initialized")?;

    let mut search_fields = Vec::new();
    match query.search_in {
        SearchDomain::Name => search_fields.push(fields.name),
        SearchDomain::Content => search_fields.push(fields.content),
        SearchDomain::Both => {
            search_fields.push(fields.name);
            search_fields.push(fields.content);
        }
    }

    let mut parser = QueryParser::for_index(&index, search_fields.clone());
    if matches!(query.search_in, SearchDomain::Name | SearchDomain::Both) {
        parser.set_field_boost(fields.name, 2.0);
    }
    parser.set_conjunction_by_default();

    let words = if types_only {
        ParsedWords {
            query: Box::new(AllQuery),
            exclusions_only: false,
            has_wildcards: false,
        }
    } else {
        // Only for the patterns wildcards become; `parse_words` refuses a typed one.
        parser.allow_regexes();
        parse_words(&parser, query.term.trim(), query.search_in)?
    };
    let ParsedWords {
        query: parsed_query,
        exclusions_only,
        has_wildcards,
    } = words;
    if (types_only || exclusions_only) && query.sort == SearchSort::Relevance {
        // Every match scores the same, so ranking by score would keep an arbitrary `limit` of them.
        query.sort = SearchSort::Modified;
        query.ascending = false;
    }
    let query = query;
    let trimmed = query.term.trim();

    let filters: Vec<Box<dyn Query>> = [
        root_filter(&query.roots, fields.path)?,
        extension_filter(&query.extensions, fields.ext)?,
    ]
    .into_iter()
    .flatten()
    .collect();
    let searcher = reader.searcher();
    let glob_matcher = build_glob_matcher(query.path_glob.as_deref())?;
    let run = |q: Box<dyn Query>, limit: usize| -> Result<Vec<SearchHit>> {
        collect(
            &searcher,
            &*with_filters(q, &filters),
            limit,
            &query,
            &fields,
        )
    };
    // The optional path glob applies to the final hits, after the limit, as before.
    let keep_glob = |hits: Vec<SearchHit>| -> Vec<SearchHit> {
        match glob_matcher.as_ref() {
            Some(matcher) => hits
                .into_iter()
                .filter(|h| matcher.is_match(&h.path))
                .collect(),
            None => hits,
        }
    };

    if types_only {
        return Ok(keep_glob(run(parsed_query, query.limit.max(1))?));
    }

    let names_searched = matches!(query.search_in, SearchDomain::Name | SearchDomain::Both);
    let main_query: Box<dyn Query> = if names_searched {
        Box::new(BoostQuery::new(parsed_query, 1.5))
    } else {
        parsed_query
    };

    // A single word also scores files whose whole name starts with it (case-sensitive), as before.
    let raw_name_prefix: Option<Box<dyn Query>> = if names_searched
        && !exclusions_only
        && !has_wildcards
        && !trimmed.contains(char::is_whitespace)
    {
        // Tantivy regexes always match the whole term and reject `^`/`$` anchors.
        let pattern = format!("{}(.|\n)*", escape(trimmed));
        RegexQuery::from_pattern(&pattern, fields.name_raw)
            .ok()
            .map(|q| Box::new(BoostQuery::new(Box::new(q), 3.0)) as Box<dyn Query>)
    } else {
        None
    };

    let Some((rest, last)) = prefix_parts(&query.term) else {
        // Not eligible for partial-word matching: exactly the previous behaviour.
        let combined = should(vec![Some(main_query), raw_name_prefix]);
        return Ok(keep_glob(run(combined, query.limit.max(1))?));
    };

    // Partial-word matching of the last word. Exact matches (the full query, without the raw-name
    // prefix) always rank first; files that only match through a prefix come after them. This holds
    // even when the term budget leaves every field unexpanded (the raw-name prefix still counts as
    // a prefix match).
    let mut prefix_branch: Vec<Option<Box<dyn Query>>> =
        expand_last_word(&index, &searcher, &search_fields, &fields, &last)?;
    prefix_branch.push(raw_name_prefix);
    if prefix_branch.iter().all(Option::is_none) {
        return Ok(keep_glob(run(main_query, query.limit.max(1))?));
    }
    let mut prefix_clauses: Vec<(Occur, Box<dyn Query>)> = Vec::new();
    if !rest.is_empty() {
        let rest_query = parser
            .parse_query(&rest)
            .with_context(|| format!("failed to parse search query: {}", rest))?;
        prefix_clauses.push((Occur::Must, rest_query));
    }
    prefix_clauses.push((Occur::Must, should(prefix_branch)));
    let prefix_query: Box<dyn Query> = Box::new(BooleanQuery::new(prefix_clauses));

    let limit = query.limit.max(1);
    if query.sort != SearchSort::Relevance {
        // Date sorts order exact and prefix matches together by date.
        return Ok(keep_glob(run(
            should(vec![Some(main_query), Some(prefix_query)]),
            limit,
        )?));
    }
    let mut hits = run(main_query.box_clone(), limit)?;
    if hits.len() < limit {
        let only_prefix: Box<dyn Query> = Box::new(BooleanQuery::new(vec![
            (Occur::Must, prefix_query),
            (Occur::MustNot, main_query),
        ]));
        let remaining = limit - hits.len();
        hits.extend(run(only_prefix, remaining)?);
    }
    Ok(keep_glob(hits))
}

struct ParsedWords {
    query: Box<dyn Query>,
    /// The words only exclude (`-draft`, `NOT draft`), so the query is "everything except".
    exclusions_only: bool,
    has_wildcards: bool,
}

/// Parses the user's words. Wildcards are expanded in the parsed form, so quotes, brackets, escapes
/// and operators are exactly the parser's.
///
/// The parser refuses words that only exclude; here they mean "everything except". With an `OR`
/// they stay refused, because its lenient reading of `NOT a OR NOT b` matches every file.
fn parse_words(parser: &QueryParser, words: &str, search_in: SearchDomain) -> Result<ParsedWords> {
    let failed = || format!("failed to parse search query: {words}");
    let typed = query_grammar::parse_query(words)
        .map_err(|_| anyhow::anyhow!("syntax error"))
        .with_context(failed)?;
    let has_or = has_or(&typed);
    let mut has_wildcards = false;
    let ast = expand_wildcards(typed, search_in, &mut has_wildcards).with_context(failed)?;
    let error = match parser.build_query_from_user_input_ast(ast.clone()) {
        Ok(query) => {
            return Ok(ParsedWords {
                query,
                exclusions_only: false,
                has_wildcards,
            })
        }
        Err(error) => error,
    };
    if matches!(error, QueryParserError::AllButQueryForbidden) && !has_or {
        let (query, errors) = parser.build_query_from_user_input_ast_lenient(ast);
        if errors
            .iter()
            .all(|e| matches!(e, QueryParserError::AllButQueryForbidden))
        {
            return Ok(ParsedWords {
                query,
                exclusions_only: true,
                has_wildcards,
            });
        }
    }
    Err(error).with_context(failed)
}

/// Whether the words hold an `OR`, at any depth.
fn has_or(ast: &UserInputAst) -> bool {
    match ast {
        UserInputAst::Clause(children) => children
            .iter()
            .any(|(occur, child)| *occur == Some(Occur::Should) || has_or(child)),
        UserInputAst::Boost(child, _) => has_or(child),
        UserInputAst::Leaf(_) => false,
    }
}

/// The fewest letters and digits a word with wildcards needs. Fewer would match much of the index.
const WILDCARD_MIN_CHARS: usize = 2;

/// Replaces each unquoted word holding a wildcard with a pattern: `*` is any run of characters and
/// `?` exactly one. A word of letters and digits matches whole words of the searched fields; one
/// with other characters (`*.pdf`, `plan_*`) matches the whole file name. Not wildcards: `*` by
/// itself (every file), and a `?` that ends a word (punctuation). A pattern the user typed
/// (`/.../`) is refused.
fn expand_wildcards(
    ast: UserInputAst,
    search_in: SearchDomain,
    found: &mut bool,
) -> Result<UserInputAst> {
    let leaf = match ast {
        UserInputAst::Clause(children) => {
            let children = children
                .into_iter()
                .map(|(occur, child)| Ok((occur, expand_wildcards(child, search_in, found)?)))
                .collect::<Result<Vec<_>>>()?;
            return Ok(UserInputAst::Clause(children));
        }
        UserInputAst::Boost(child, boost) => {
            let child = expand_wildcards(*child, search_in, found)?;
            return Ok(UserInputAst::Boost(Box::new(child), boost));
        }
        UserInputAst::Leaf(leaf) => leaf,
    };
    let literal = match *leaf {
        UserInputLeaf::Regex { .. } => anyhow::bail!("typed patterns are not supported"),
        UserInputLeaf::Literal(literal) if literal.delimiter == Delimiter::None => literal,
        other => return Ok(UserInputAst::Leaf(Box::new(other))),
    };
    let Some(pattern) = wildcard_pattern(&literal.phrase)? else {
        return Ok(UserInputAst::Leaf(Box::new(UserInputLeaf::Literal(
            literal,
        ))));
    };
    let on = |field: &str| {
        UserInputAst::Leaf(Box::new(UserInputLeaf::Regex {
            field: Some(field.to_string()),
            pattern: pattern.clone(),
        }))
    };
    *found = true;
    Ok(match literal.field_name.as_deref() {
        Some(field) => on(field),
        None if !literal.phrase.chars().all(is_wildcard_word_char) => on("name_raw"),
        None => match search_in {
            SearchDomain::Name => on("name"),
            SearchDomain::Content => on("content"),
            SearchDomain::Both => UserInputAst::Clause(vec![
                (Some(Occur::Should), on("name")),
                (Some(Occur::Should), on("content")),
            ]),
        },
    })
}

fn is_wildcard_word_char(c: char) -> bool {
    c.is_alphanumeric() || c == '*' || c == '?'
}

/// The pattern for one unquoted word, or None when it holds no wildcard.
fn wildcard_pattern(word: &str) -> Result<Option<String>> {
    let word = word.trim_end_matches('?');
    // A backslash escapes; a slash is in no word or file name; `~` is fuzzy-search syntax.
    if word == "*" || !word.contains(['*', '?']) || word.contains(['\\', '/', '~']) {
        return Ok(None);
    }
    anyhow::ensure!(
        word.chars().filter(|c| c.is_alphanumeric()).count() >= WILDCARD_MIN_CHARS,
        "a wildcard needs at least {WILDCARD_MIN_CHARS} letters or digits: {word}"
    );
    let mut pattern = String::from("(?i:");
    let mut previous = ' ';
    for c in word.chars() {
        match c {
            '*' if previous == '*' => {}
            '*' => pattern.push_str("(.|\n)*"),
            '?' => pattern.push_str("(.|\n)"),
            c => pattern.push_str(&escape(&c.to_string())),
        }
        previous = c;
    }
    pattern.push(')');
    Ok(Some(pattern))
}

/// The most distinct terms a partial last word may expand to, across all searched fields.
const PREFIX_TERM_BUDGET: usize = 1000;
/// The shortest partial word that is expanded.
const PREFIX_MIN_CHARS: usize = 3;

/// For a query whose last word may be partial, the rest of the query and the raw last word.
/// Only plain words and simple `field:value` filters qualify, with no boolean operators anywhere
/// and a plain word last; everything else keeps the parser's exact meaning (quotes, groups, `+`,
/// `-`, ranges, comparisons, wildcards, boosts, escapes). A query ending in whitespace is complete.
fn prefix_parts(raw: &str) -> Option<(String, String)> {
    if raw.ends_with(char::is_whitespace) {
        return None;
    }
    let chunks: Vec<&str> = raw.split_whitespace().collect();
    let (last, rest) = chunks.split_last()?;
    let is_word = |c: &str| !c.is_empty() && c.chars().all(char::is_alphanumeric);
    let is_filter = |c: &str| match c.split_once(':') {
        Some((field, value)) => {
            !field.is_empty()
                && field
                    .chars()
                    .all(|ch| ch.is_ascii_alphabetic() || ch == '_')
                && !value.is_empty()
                && value
                    .chars()
                    .all(|ch| ch.is_alphanumeric() || matches!(ch, '.' | '_' | '-'))
        }
        None => false,
    };
    let is_operator = |c: &str| matches!(c, "AND" | "OR" | "NOT");
    if !is_word(last) || chunks.iter().any(|c| is_operator(c)) {
        return None;
    }
    if !rest.iter().all(|c| is_word(c) || is_filter(c)) {
        return None;
    }
    Some((rest.join(" "), (*last).to_string()))
}

/// One term-set query per searched field for the terms that start with the last word as that
/// field's analyzer sees it (so case is folded the way the index folds it). Names are expanded
/// first and keep their 2× weight. A field whose matches would exceed the remaining budget, or
/// whose analyzer does not turn the word into one token of at least three characters, is left out.
fn expand_last_word(
    index: &tantivy::Index,
    searcher: &tantivy::Searcher,
    search_fields: &[Field],
    fields: &indexer::IndexFields,
    last: &str,
) -> Result<Vec<Option<Box<dyn Query>>>> {
    let mut ordered: Vec<Field> = search_fields.to_vec();
    ordered.sort_by_key(|f| if *f == fields.name { 0 } else { 1 });
    let mut budget = PREFIX_TERM_BUDGET;
    let mut queries: Vec<Option<Box<dyn Query>>> = Vec::new();
    for field in ordered {
        let mut analyzer = index.tokenizer_for_field(field)?;
        let mut tokens = Vec::new();
        let mut stream = analyzer.token_stream(last);
        while stream.advance() {
            tokens.push(stream.token().text.clone());
        }
        let [token] = tokens.as_slice() else { continue };
        if token.chars().count() < PREFIX_MIN_CHARS {
            continue;
        }
        let Some(terms) = terms_with_prefix(searcher, field, token, budget)? else {
            continue;
        };
        if terms.is_empty() {
            continue;
        }
        budget -= terms.len();
        let set: Box<dyn Query> = Box::new(TermSetQuery::new(
            terms.iter().map(|t| Term::from_field_text(field, t)),
        ));
        queries.push(Some(if field == fields.name {
            Box::new(BoostQuery::new(set, 2.0))
        } else {
            set
        }));
    }
    Ok(queries)
}

/// The distinct terms of `field` starting with `prefix` across all segments, or None when there are
/// more than `budget` (each segment's scan stops after `budget + 1` matches).
fn terms_with_prefix(
    searcher: &tantivy::Searcher,
    field: Field,
    prefix: &str,
    budget: usize,
) -> Result<Option<BTreeSet<String>>> {
    let mut found = BTreeSet::new();
    for segment in searcher.segment_readers() {
        let inverted = segment.inverted_index(field)?;
        let mut stream = inverted
            .terms()
            .range()
            .ge(prefix.as_bytes())
            .into_stream()?;
        let mut seen_here = 0;
        while stream.advance() {
            let key = stream.key();
            if !key.starts_with(prefix.as_bytes()) {
                break;
            }
            seen_here += 1;
            if let Ok(text) = std::str::from_utf8(key) {
                found.insert(text.to_string());
            }
            if seen_here > budget || found.len() > budget {
                return Ok(None);
            }
        }
    }
    Ok(Some(found))
}

/// `Should` of the present clauses (a single clause is returned as is).
fn should(clauses: Vec<Option<Box<dyn Query>>>) -> Box<dyn Query> {
    let mut present: Vec<Box<dyn Query>> = clauses.into_iter().flatten().collect();
    if present.len() == 1 {
        return present.pop().unwrap();
    }
    Box::new(BooleanQuery::new(
        present.into_iter().map(|q| (Occur::Should, q)).collect(),
    ))
}

fn with_filters(query: Box<dyn Query>, filters: &[Box<dyn Query>]) -> Box<dyn Query> {
    if filters.is_empty() {
        return query;
    }
    let mut clauses = vec![(Occur::Must, query)];
    clauses.extend(filters.iter().map(|f| (Occur::Must, f.box_clone())));
    Box::new(BooleanQuery::new(clauses))
}

/// Runs one query and returns its hits in final order: by date for date sorts (unknown dates last
/// either way), otherwise by score with newer files first on ties (the tie-break orders the hits
/// that made the limit; it does not choose between them).
fn collect(
    searcher: &tantivy::Searcher,
    query: &dyn Query,
    limit: usize,
    search: &SearchQuery,
    fields: &indexer::IndexFields,
) -> Result<Vec<SearchHit>> {
    let top = TopDocs::with_limit(limit.max(1));
    let date_field = match search.sort {
        SearchSort::Relevance => None,
        SearchSort::Modified => Some("mtime"),
        SearchSort::Created => Some("created"),
        SearchSort::Added => Some("added"),
    };
    let top_docs: Vec<(f32, tantivy::DocAddress)> = match date_field {
        None => searcher
            .search(query, &top.order_by_score())
            .context("tantivy search execution failed")?,
        Some(field) => searcher
            .search(
                query,
                &top.order_by_fast_field::<i64>(
                    field,
                    if search.ascending {
                        Order::Asc
                    } else {
                        Order::Desc
                    },
                ),
            )
            .context("tantivy search execution failed")?
            .into_iter()
            .map(|(_, address)| (0.0, address))
            .collect(),
    };

    let mut hits = Vec::with_capacity(top_docs.len());
    for (score, address) in top_docs {
        let doc: TantivyDocument = searcher
            .doc(address)
            .context("failed to fetch stored document")?;
        let path = field_text(&doc, fields.path)
            .unwrap_or_default()
            .to_string();
        let name = field_text(&doc, fields.name)
            .unwrap_or_default()
            .to_string();
        hits.push(SearchHit {
            path,
            name,
            score,
            modified_at: field_i64(&doc, fields.mtime),
            created_at: field_i64(&doc, fields.created),
            added_at: field_i64(&doc, fields.added),
            size: field_u64(&doc, fields.size),
        });
    }
    if search.sort == SearchSort::Relevance {
        hits.sort_by(|a, b| {
            b.score
                .partial_cmp(&a.score)
                .unwrap_or(Ordering::Equal)
                .then_with(|| b.modified_at.unwrap_or(0).cmp(&a.modified_at.unwrap_or(0)))
        });
    }
    Ok(hits)
}

/// Matches documents whose `path` term is a root or lies below it. `path` is indexed as one raw
/// term, and Tantivy regexes match the whole term, so no anchors are used. `(.|\n)` lets the suffix
/// cross line feeds, which are legal in macOS file names.
fn root_filter(roots: &[String], path_field: Field) -> Result<Option<Box<dyn Query>>> {
    let mut clauses: Vec<(Occur, Box<dyn Query>)> = Vec::new();
    for raw in roots {
        // Fail closed on anything that is not an absolute path; "" must not widen to "/".
        anyhow::ensure!(
            raw.starts_with('/'),
            "root filter needs absolute paths, got {raw:?}"
        );
        let pattern = root_pattern(raw);
        let regex = RegexQuery::from_pattern(&pattern, path_field)
            .with_context(|| format!("invalid root filter for {raw}"))?;
        clauses.push((Occur::Should, Box::new(regex)));
    }
    if clauses.is_empty() {
        return Ok(None);
    }
    // A pure filter: it adds nothing to the score, so overlapping roots cannot change ranking.
    Ok(Some(Box::new(ConstScoreQuery::new(
        Box::new(BooleanQuery::new(clauses)),
        0.0,
    ))))
}

/// Matches documents with one of `extensions`, in any case: the index keeps the extension as the
/// file name spells it (`REPORT.PDF`). Like the folder filter, it adds nothing to the score.
fn extension_filter(extensions: &[String], ext_field: Field) -> Result<Option<Box<dyn Query>>> {
    if extensions.is_empty() {
        return Ok(None);
    }
    let mut patterns = Vec::with_capacity(extensions.len());
    for raw in extensions {
        // Fail closed: nothing here may carry pattern syntax.
        anyhow::ensure!(
            !raw.is_empty() && raw.chars().all(|c| c.is_ascii_alphanumeric()),
            "file type filter needs plain extensions, got {raw:?}"
        );
        patterns.push(
            raw.chars()
                .map(|c| format!("[{}{}]", c.to_ascii_lowercase(), c.to_ascii_uppercase()))
                .collect::<String>(),
        );
    }
    let regex = RegexQuery::from_pattern(&format!("({})", patterns.join("|")), ext_field)
        .context("invalid file type filter")?;
    Ok(Some(Box::new(ConstScoreQuery::new(Box::new(regex), 0.0))))
}

fn root_pattern(raw: &str) -> String {
    let trimmed = raw.trim_end_matches('/');
    if trimmed.is_empty() {
        "/(.|\n)*".to_string()
    } else {
        format!("{}(/(.|\n)*)?", escape(trimmed))
    }
}

fn build_glob_matcher(pattern: Option<&str>) -> Result<Option<GlobMatcher>> {
    let Some(raw) = pattern.map(str::trim).filter(|p| !p.is_empty()) else {
        return Ok(None);
    };

    let glob = GlobBuilder::new(raw)
        .case_insensitive(true)
        .build()
        .with_context(|| format!("invalid glob pattern: {}", raw))?;

    Ok(Some(glob.compile_matcher()))
}

fn field_text(doc: &TantivyDocument, field: Field) -> Option<&str> {
    doc.get_first(field).and_then(|value| value.as_str())
}

fn field_i64(doc: &TantivyDocument, field: Field) -> Option<i64> {
    doc.get_first(field).and_then(|value| value.as_i64())
}

fn field_u64(doc: &TantivyDocument, field: Field) -> Option<u64> {
    doc.get_first(field).and_then(|value| value.as_u64())
}

#[cfg(test)]
mod tests {
    use super::{prefix_parts, search, SearchDomain, SearchHit, SearchQuery, SearchSort};
    use crate::scanner::FileMeta;
    use crate::{add_or_update_file, commit, init_index};
    use std::sync::atomic::{AtomicU64, Ordering};
    use tempfile::tempdir;

    static NEXT_INODE: AtomicU64 = AtomicU64::new(1);

    fn meta(path: &str, name: &str, ext: Option<&str>) -> FileMeta {
        let inode = NEXT_INODE.fetch_add(1, Ordering::Relaxed);
        FileMeta {
            path: path.into(),
            name: name.into(),
            ext: ext.map(|e| e.into()),
            modified_at: 100,
            size: 42,
            inode,
            dev: 1,
            change_token: 0,
            ..FileMeta::default()
        }
    }

    #[test]
    fn searches_content_and_name() {
        let _guard = crate::TEST_MUTEX.lock().unwrap();
        let dir = tempdir().unwrap();
        init_index(dir.path().to_str().unwrap()).unwrap();

        let _ = add_or_update_file(
            meta(
                dir.path().join("docs/note.md").to_str().unwrap(),
                "note.md",
                Some("md"),
            ),
            Some("rust search prototype".into()),
            false,
        )
        .unwrap();
        let _ = add_or_update_file(
            meta(
                dir.path().join("src/main.rs").to_str().unwrap(),
                "main.rs",
                Some("rs"),
            ),
            Some("fn main() {}".into()),
            false,
        )
        .unwrap();
        commit().unwrap();

        let content_hits = search(SearchQuery {
            term: "rust".into(),
            search_in: SearchDomain::Content,
            path_glob: None,
            roots: Vec::new(),
            limit: 10,
            ..SearchQuery::default()
        })
        .unwrap();
        assert_eq!(content_hits.len(), 1);
        assert!(content_hits[0].path.ends_with("docs/note.md"));

        let name_hits = search(SearchQuery {
            term: "main".into(),
            search_in: SearchDomain::Name,
            path_glob: None,
            roots: Vec::new(),
            limit: 10,
            ..SearchQuery::default()
        })
        .unwrap();
        assert_eq!(name_hits.len(), 1);
        assert!(name_hits[0].path.ends_with("src/main.rs"));
    }

    #[test]
    fn applies_glob_filter() {
        let _guard = crate::TEST_MUTEX.lock().unwrap();
        let dir = tempdir().unwrap();
        init_index(dir.path().to_str().unwrap()).unwrap();

        let _ = add_or_update_file(
            meta(
                dir.path().join("readme.md").to_str().unwrap(),
                "readme.md",
                Some("md"),
            ),
            Some("introduction".into()),
            false,
        )
        .unwrap();
        let _ = add_or_update_file(
            meta(
                dir.path().join("docs/todo.txt").to_str().unwrap(),
                "todo.txt",
                Some("txt"),
            ),
            Some("introduction".into()),
            false,
        )
        .unwrap();
        commit().unwrap();

        let hits = search(SearchQuery {
            term: "introduction".into(),
            search_in: SearchDomain::Both,
            path_glob: Some("**/*.md".into()),
            roots: Vec::new(),
            limit: 10,
            ..SearchQuery::default()
        })
        .unwrap();

        assert_eq!(hits.len(), 1);
        assert!(hits[0].path.ends_with("readme.md"));
    }

    fn query(term: &str, roots: &[&str], limit: usize) -> SearchQuery {
        SearchQuery {
            term: term.into(),
            search_in: SearchDomain::Both,
            path_glob: None,
            roots: roots.iter().map(|r| r.to_string()).collect(),
            limit,
            ..SearchQuery::default()
        }
    }

    fn add(path: &str, content: &str) {
        let name = path.rsplit('/').next().unwrap();
        add_or_update_file(meta(path, name, Some("txt")), Some(content.into()), false).unwrap();
    }

    #[test]
    fn root_filter_applies_before_the_limit() {
        let _guard = crate::TEST_MUTEX.lock().unwrap();
        let dir = tempdir().unwrap();
        init_index(dir.path().to_str().unwrap()).unwrap();

        // Disabled folder: many documents that score higher than the one eligible document.
        for i in 0..30 {
            add(&format!("/Archive/n{i}.txt"), "budget budget budget budget");
        }
        add("/Work/plan.txt", "budget");
        add("/WorkArchive/old.txt", "budget budget budget");
        add("/Work/line\nfeed/inner.txt", "budget");
        commit().unwrap();

        let hits = search(query("budget", &["/Work"], 2)).unwrap();
        let paths: Vec<&str> = hits.iter().map(|h| h.path.as_str()).collect();
        assert_eq!(hits.len(), 2, "{paths:?}");
        assert!(paths.contains(&"/Work/plan.txt"));
        assert!(paths.contains(&"/Work/line\nfeed/inner.txt"));

        // A trailing slash on the root means the same folder.
        assert_eq!(search(query("budget", &["/Work/"], 10)).unwrap().len(), 2);
        // The root itself as an exact path also matches.
        assert_eq!(
            search(query("plan", &["/Work/plan.txt"], 10))
                .unwrap()
                .len(),
            1
        );
        // Not an absolute path: the search fails instead of widening the filter.
        assert!(search(query("budget", &[""], 10)).is_err());
        assert!(search(query("budget", &["Work"], 10)).is_err());
        // "/" covers everything; no roots means no filter.
        assert_eq!(search(query("budget", &["/"], 100)).unwrap().len(), 33);
        assert_eq!(search(query("budget", &[], 100)).unwrap().len(), 33);
    }

    #[test]
    fn overlapping_roots_do_not_change_ranking() {
        let _guard = crate::TEST_MUTEX.lock().unwrap();
        let dir = tempdir().unwrap();
        init_index(dir.path().to_str().unwrap()).unwrap();

        add("/Work/deep/nested.txt", "ledger");
        add("/Work/top.txt", "ledger ledger ledger");
        commit().unwrap();

        let single = search(query("ledger", &["/Work"], 10)).unwrap();
        let nested = search(query("ledger", &["/Work", "/Work/deep"], 10)).unwrap();
        let order = |hits: &[SearchHit]| {
            hits.iter()
                .map(|h| (h.path.clone(), h.score))
                .collect::<Vec<_>>()
        };
        assert_eq!(order(&single), order(&nested));
    }

    #[test]
    fn root_filter_escapes_regex_characters() {
        let _guard = crate::TEST_MUTEX.lock().unwrap();
        let dir = tempdir().unwrap();
        init_index(dir.path().to_str().unwrap()).unwrap();

        add("/a+b (1)/x.txt", "quarterly");
        add("/aab (1)/y.txt", "quarterly");
        commit().unwrap();

        let hits = search(query("quarterly", &["/a+b (1)"], 10)).unwrap();
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].path, "/a+b (1)/x.txt");
    }

    #[test]
    fn name_prefix_boost_matches_partial_names() {
        let _guard = crate::TEST_MUTEX.lock().unwrap();
        let dir = tempdir().unwrap();
        init_index(dir.path().to_str().unwrap()).unwrap();

        add("/docs/hypertension-plan.txt", "unrelated words");
        add("/docs/hypertensive\nnotes.txt", "other words");
        commit().unwrap();

        let hits = search(SearchQuery {
            term: "hypert".into(),
            search_in: SearchDomain::Name,
            ..SearchQuery::default()
        })
        .unwrap();
        assert_eq!(hits.len(), 2, "a line feed after the prefix still matches");
    }

    fn add_dated(path: &str, content: &str, mtime: i64, created: Option<i64>, added: Option<i64>) {
        let name = path.rsplit('/').next().unwrap();
        let mut file = meta(path, name, Some("txt"));
        file.modified_at = mtime;
        file.created_at = created;
        file.added_at = added;
        add_or_update_file(file, Some(content.into()), false).unwrap();
    }

    fn sorted_paths(term: &str, roots: &[&str], limit: usize, sort: SearchSort) -> Vec<String> {
        let hits = search(SearchQuery {
            sort,
            ..query(term, roots, limit)
        })
        .unwrap();
        hits.into_iter().map(|h| h.path).collect()
    }

    #[test]
    fn date_sorts_rank_every_match_before_the_limit() {
        let _guard = crate::TEST_MUTEX.lock().unwrap();
        let dir = tempdir().unwrap();
        init_index(dir.path().to_str().unwrap()).unwrap();

        // Many old documents that score far higher than the new ones.
        for i in 0..40 {
            add_dated(
                &format!("/Work/old{i}.txt"),
                "memo memo memo memo",
                1_000 + i,
                Some(10 + i),
                Some(20 + i),
            );
        }
        add_dated("/Work/newest.txt", "memo", 9_000, Some(8_000), Some(7_000));
        add_dated("/Work/newer.txt", "memo", 8_000, Some(9_000), Some(-5));
        add_dated("/Work/undated.txt", "memo", 7_500, None, None);
        // Newest of all, but outside the root: the filter applies before the limit.
        add_dated(
            "/Elsewhere/x.txt",
            "memo",
            99_999,
            Some(99_999),
            Some(99_999),
        );
        commit().unwrap();

        assert_eq!(
            sorted_paths("memo", &["/Work"], 2, SearchSort::Modified),
            ["/Work/newest.txt", "/Work/newer.txt"]
        );
        assert_eq!(
            sorted_paths("memo", &["/Work"], 2, SearchSort::Created),
            ["/Work/newer.txt", "/Work/newest.txt"]
        );
        assert_eq!(
            sorted_paths("memo", &["/Work"], 1, SearchSort::Added),
            ["/Work/newest.txt"]
        );

        // Oldest first also ranks every match before the limit, and still puts unknown dates last.
        let oldest = |sort, limit| {
            let q = SearchQuery {
                sort,
                ascending: true,
                ..query("memo", &["/Work"], limit)
            };
            search(q)
                .unwrap()
                .into_iter()
                .map(|h| h.path)
                .collect::<Vec<_>>()
        };
        assert_eq!(oldest(SearchSort::Added, 1), ["/Work/newer.txt"]);
        assert_eq!(oldest(SearchSort::Modified, 1), ["/Work/old0.txt"]);
        assert_eq!(
            oldest(SearchSort::Created, 100).last().unwrap(),
            "/Work/undated.txt"
        );

        // Every match is returned; a negative (pre-1970) date ranks below every later date, and
        // documents without the date come last rather than being dropped.
        let added = sorted_paths("memo", &["/Work"], 100, SearchSort::Added);
        assert_eq!(added.len(), 43);
        assert_eq!(added[added.len() - 2], "/Work/newer.txt");
        assert_eq!(added.last().unwrap(), "/Work/undated.txt");
        let created = sorted_paths("memo", &["/Work"], 100, SearchSort::Created);
        assert_eq!(created.last().unwrap(), "/Work/undated.txt");

        // Hits carry the stored dates; relevance ranking is unchanged.
        let hits = search(SearchQuery {
            sort: SearchSort::Created,
            ..query("newer", &["/Work"], 5)
        })
        .unwrap();
        assert_eq!(hits[0].created_at, Some(9_000));
        assert_eq!(hits[0].added_at, Some(-5));
        assert_eq!(hits[0].modified_at, Some(8_000));
        let relevance = sorted_paths("memo", &["/Work"], 1, SearchSort::Relevance);
        assert!(relevance[0].starts_with("/Work/old"), "{relevance:?}");
    }

    fn add_named(path: &str, body: &str, mtime: i64) {
        let name = path.rsplit('/').next().unwrap();
        let ext = name.rsplit_once('.').map(|(_, e)| e);
        let mut file = meta(path, name, ext);
        file.modified_at = mtime;
        add_or_update_file(file, Some(body.into()), false).unwrap();
    }

    fn names(
        term: &str,
        scope: SearchDomain,
        roots: &[&str],
        limit: usize,
        sort: SearchSort,
    ) -> Vec<String> {
        let q = SearchQuery {
            search_in: scope,
            sort,
            ..query(term, roots, limit)
        };
        search(q).unwrap().into_iter().map(|h| h.name).collect()
    }

    #[test]
    fn partial_last_word_matches_names_and_text() {
        let _guard = crate::TEST_MUTEX.lock().unwrap();
        let dir = tempdir().unwrap();
        init_index(dir.path().to_str().unwrap()).unwrap();
        add_named("/D/Hypertension protocol.docx", "clinic follow up", 10);
        add_named("/D/Grant budget FY27.pdf", "personnel travel", 20);
        add_named("/D/notes.txt", "blood pressure readings", 30);
        add_named("/D/Leitlinie.txt", "Ärztliche Leitlinie", 40);
        add_named("/D/protocol.docx", "trial", 50);
        add_named("/D/protocol.pdf", "trial", 60);
        add_named("/D/rhetoric.txt", "hyperbole budgeting", 70);
        commit().unwrap();

        let both = |t: &str| names(t, SearchDomain::Both, &[], 10, SearchSort::Relevance);
        assert_eq!(both("hypert"), ["Hypertension protocol.docx"]);
        assert_eq!(both("Hypert"), ["Hypertension protocol.docx"]);
        assert_eq!(both("budg"), ["Grant budget FY27.pdf", "rhetoric.txt"]);
        assert_eq!(both("BUDG"), ["Grant budget FY27.pdf", "rhetoric.txt"]);
        // Ineligible syntax is not expanded: each would find rhetoric.txt if it were.
        for q in [
            "budg OR zzzz",
            "\"budg\"",
            "+budg",
            "budg*x",
            "budg ",
            "NOT zzzz budg",
        ] {
            assert!(
                both(q).iter().all(|n| n != "rhetoric.txt"),
                "{q}: {:?}",
                both(q)
            );
        }
        // An operator query whose last word has partial matches keeps its exact meaning: the exact
        // matches stay, the partial-only ones do not appear.
        let or_query = names(
            "trial OR budg",
            SearchDomain::Content,
            &[],
            10,
            SearchSort::Relevance,
        );
        assert!(
            or_query.contains(&"protocol.docx".to_string()),
            "{or_query:?}"
        );
        assert!(
            !or_query.contains(&"rhetoric.txt".to_string()),
            "{or_query:?}"
        );
        assert_eq!(both("ärzt"), ["Leitlinie.txt"]);
        assert_eq!(
            names(
                "blood press",
                SearchDomain::Content,
                &[],
                10,
                SearchSort::Relevance
            ),
            ["notes.txt"]
        );
        // Name scope does not reach into text.
        assert!(names("press", SearchDomain::Name, &[], 10, SearchSort::Relevance).is_empty());
        // A field filter before the partial word keeps its meaning.
        assert_eq!(
            both("ext:docx proto").len(),
            2,
            "{:?}",
            both("ext:docx proto")
        );
        assert!(both("ext:docx proto").iter().all(|n| n.ends_with(".docx")));
        // A saved quick filter: file types AND the user's words, whose own OR stays inside.
        let mut saved = both("(ext:pdf OR ext:docx) AND (budget OR hypertension OR rhetoric)");
        saved.sort();
        assert_eq!(
            saved,
            ["Grant budget FY27.pdf", "Hypertension protocol.docx"]
        );
        assert_eq!(
            both("(ext:txt) AND (budget OR hypertension OR rhetoric)"),
            ["rhetoric.txt"]
        );
        // Purely negative words are joined without brackets (a bracketed group of only
        // exclusions matches nothing).
        // The form the quick-filter composer produces for words with an escaped quote: the
        // words' OR stays inside the file-type constraint (rhetoric.txt is not a PDF or DOCX).
        assert_eq!(
            both("(ext:pdf OR ext:docx) AND (\"a\\\"b\" OR rhetoric)"),
            Vec::<String>::new()
        );
        // A lowercase "or" is a word, not an operator.
        assert_eq!(both("budget or hypertension").len(), 0);
        assert_eq!(both("budget OR hypertension").len(), 2);
        let mut excluded = both("(ext:pdf OR ext:docx) -hypertension");
        excluded.sort();
        assert_eq!(
            excluded,
            ["Grant budget FY27.pdf", "protocol.docx", "protocol.pdf"]
        );
        // Two letters are not expanded ("hyperbole" is in rhetoric.txt's text).
        assert!(names("hy", SearchDomain::Content, &[], 10, SearchSort::Relevance).is_empty());
        assert_eq!(
            names("hyp", SearchDomain::Content, &[], 10, SearchSort::Relevance),
            ["rhetoric.txt"]
        );
    }

    fn add_typed(path: &str, ext: &str, content: &str, mtime: i64) {
        let name = path.rsplit('/').next().unwrap();
        let mut file = meta(path, name, Some(ext));
        file.modified_at = mtime;
        add_or_update_file(file, Some(content.to_string()), true).unwrap();
    }

    fn typed(term: &str, exts: &[&str], roots: &[&str], limit: usize) -> Vec<String> {
        let q = SearchQuery {
            extensions: exts.iter().map(|e| e.to_string()).collect(),
            ..query(term, roots, limit)
        };
        let mut found: Vec<String> = search(q).unwrap().into_iter().map(|h| h.name).collect();
        found.sort();
        found
    }

    #[test]
    fn file_types_filter_any_search() {
        let _guard = crate::TEST_MUTEX.lock().unwrap();
        let dir = tempdir().unwrap();
        init_index(dir.path().to_str().unwrap()).unwrap();
        add_typed("/W/plan.pdf", "pdf", "budget", 10);
        add_typed("/W/SCAN.PDF", "PDF", "budget", 20);
        add_typed("/W/memo.docx", "docx", "budget rhetoric", 30);
        add_typed("/W/old.doc", "doc", "budget", 40);
        add_typed("/W/notes.txt", "txt", "budget rhetoric", 50);
        add_typed("/Other/else.pdf", "pdf", "budget", 60);
        commit().unwrap();

        // Whole and partial words, either case of the extension, inside the folders only.
        for word in ["budget", "budg"] {
            assert_eq!(typed(word, &["pdf"], &["/W"], 10), ["SCAN.PDF", "plan.pdf"]);
            assert_eq!(
                typed(word, &["PDF", "docx"], &["/W"], 10),
                ["SCAN.PDF", "memo.docx", "plan.pdf"]
            );
        }
        // "doc" is the whole extension, never the start of one.
        assert_eq!(typed("budget", &["doc"], &["/W"], 10), ["old.doc"]);
        // The words' own OR, and a typed ext:, stay inside the chosen types.
        assert_eq!(
            typed("rhetoric OR budget", &["docx"], &["/W"], 10),
            ["memo.docx"]
        );
        assert_eq!(
            typed("ext:txt budget", &["pdf"], &["/W"], 10),
            Vec::<String>::new()
        );
        // The filter applies before the limit.
        assert_eq!(typed("budget", &["txt"], &["/W"], 1), ["notes.txt"]);

        // Anything but plain letters and digits fails instead of widening the search.
        for bad in ["", "p.f", "pdf|txt", ".*", "tar gz"] {
            let q = SearchQuery {
                extensions: vec!["pdf".into(), bad.into()],
                ..query("budget", &["/W"], 10)
            };
            assert!(search(q).is_err(), "{bad:?}");
        }
    }

    #[test]
    fn file_types_alone_list_the_newest_files() {
        let _guard = crate::TEST_MUTEX.lock().unwrap();
        let dir = tempdir().unwrap();
        init_index(dir.path().to_str().unwrap()).unwrap();
        for i in 0..20 {
            add_typed(&format!("/W/f{i:02}.pdf"), "pdf", "x", 100 - i);
        }
        add_typed("/W/new.txt", "txt", "x", 900);
        add_typed("/W/last.pdf", "pdf", "x", 500);
        commit().unwrap();
        let ordered = |sort, ascending| -> Vec<String> {
            let q = SearchQuery {
                extensions: vec!["pdf".into()],
                sort,
                ascending,
                ..query("  ", &["/W"], 2)
            };
            search(q).unwrap().into_iter().map(|h| h.name).collect()
        };
        assert_eq!(
            ordered(SearchSort::Relevance, false),
            ["last.pdf", "f00.pdf"]
        );
        assert_eq!(ordered(SearchSort::Modified, true), ["f19.pdf", "f18.pdf"]);
        // No words and no types is still no search.
        assert!(search(query("", &["/W"], 10)).unwrap().is_empty());
    }

    #[test]
    fn exclusion_only_words_mean_everything_except() {
        let _guard = crate::TEST_MUTEX.lock().unwrap();
        let dir = tempdir().unwrap();
        init_index(dir.path().to_str().unwrap()).unwrap();
        add_typed("/W/a.pdf", "pdf", "final", 1);
        add_typed("/W/b.pdf", "pdf", "draft", 2);
        add_typed("/W/-draft-c.pdf", "pdf", "final", 3);
        add_typed("/W/d.pdf", "pdf", "secret", 4);
        add_typed("/W/e.txt", "txt", "final", 5);
        add_typed("/Other/f.pdf", "pdf", "final", 6);
        commit().unwrap();

        for words in ["-draft", "NOT draft"] {
            assert_eq!(
                typed(words, &["pdf"], &["/W"], 10),
                ["a.pdf", "d.pdf"],
                "{words}"
            );
            assert_eq!(typed(words, &[], &["/W"], 10), ["a.pdf", "d.pdf", "e.txt"]);
        }
        assert_eq!(typed("-draft -secret", &["pdf"], &["/W"], 10), ["a.pdf"]);
        assert_eq!(typed("final -draft", &["pdf"], &["/W"], 10), ["a.pdf"]);
        // A quoted OR is a word like any other.
        assert_eq!(
            typed("-\"draft OR x\" -secret", &["pdf"], &["/W"], 10),
            ["-draft-c.pdf", "a.pdf", "b.pdf"]
        );
        // Nothing to rank by, so the newest are kept when the limit cuts.
        assert_eq!(typed("-draft", &["pdf"], &["/W"], 1), ["d.pdf"]);
        // Still refused: an OR of exclusions, and genuine mistakes next to an exclusion.
        for bad in [
            "NOT draft OR NOT secret",
            "(-draft)OR(-secret)",
            "-\"x\" OR -secret",
            "-nosuchfield:x",
            "-mtime:abc",
        ] {
            assert!(search(query(bad, &["/W"], 10)).is_err(), "{bad}");
        }
    }

    #[test]
    fn wildcards_match_words_and_file_names() {
        let _guard = crate::TEST_MUTEX.lock().unwrap();
        let dir = tempdir().unwrap();
        init_index(dir.path().to_str().unwrap()).unwrap();
        add_typed("/W/a.txt", "txt", "Budget", 1);
        add_typed("/W/b.txt", "txt", "budgeting draft", 2);
        add_typed("/W/c.txt", "txt", "forgetting", 3);
        add_typed("/W/Budgets 2026.PDF", "PDF", "x", 4);
        add_typed("/W/plan_v1.docx", "docx", "heart failures", 5);
        add_typed("/W/what.txt", "txt", "what", 6);
        add_typed("/Other/budgie.txt", "txt", "budgie", 7);
        commit().unwrap();
        let find = |words: &str| typed(words, &[], &["/W"], 10);
        let none = Vec::<String>::new();

        // Start, middle and end of a word, whatever the case; `?` is exactly one character.
        for words in ["budg*", "BUDG*", "b*dg*"] {
            assert_eq!(
                find(words),
                ["Budgets 2026.PDF", "a.txt", "b.txt"],
                "{words}"
            );
        }
        assert_eq!(find("*getting"), ["c.txt"]);
        assert_eq!(find("b?dget"), ["a.txt"]);
        assert_eq!(find("budget*"), ["Budgets 2026.PDF", "a.txt", "b.txt"]);
        // With operators, brackets, other words, field names and ticked types.
        assert_eq!(find("budg* draft"), ["b.txt"]);
        assert_eq!(find("budg* -draft"), ["Budgets 2026.PDF", "a.txt"]);
        assert_eq!(
            find("(budg* OR forg*) NOT dra*"),
            ["Budgets 2026.PDF", "a.txt", "c.txt"]
        );
        assert_eq!(find("-budg* -forg* -what"), ["plan_v1.docx"]);
        assert_eq!(find("name:budg*"), ["Budgets 2026.PDF"]);
        assert_eq!(find("content:budg*"), ["a.txt", "b.txt"]);
        assert_eq!(find("ext:doc*"), ["plan_v1.docx"]);
        assert_eq!(typed("budg*", &["pdf"], &["/W"], 10), ["Budgets 2026.PDF"]);
        // The scope limits where a wildcard looks.
        let scoped = |scope| {
            let mut found = names("budg*", scope, &["/W"], 10, SearchSort::Relevance);
            found.sort();
            found
        };
        assert_eq!(scoped(SearchDomain::Name), ["Budgets 2026.PDF"]);
        assert_eq!(scoped(SearchDomain::Content), ["a.txt", "b.txt"]);
        // Other characters: the whole file name, in any case; a dot is only a dot.
        assert_eq!(find("*.pdf"), ["Budgets 2026.PDF"]);
        assert_eq!(find("PLAN_*.docx"), ["plan_v1.docx"]);
        assert_eq!(find("plan_v?.docx"), ["plan_v1.docx"]);
        assert_eq!(find("lan_*"), none);
        assert_eq!(find("*budgets.2026*"), none);

        // Not wildcards: a closing question mark, quoted stars, and a phrase's own star.
        assert_eq!(find("what?"), ["what.txt"]);
        assert_eq!(find("\"budg*\""), none);
        assert_eq!(find("\"heart fail\"*"), ["plan_v1.docx"]);
        for phrase in [
            "'heart f* failures'",
            "content:'heart f* failures'",
            "content:\"heart f*\"",
        ] {
            assert_eq!(find(phrase), none, "{phrase}");
        }
        assert_eq!(find("content:'heart failures'"), ["plan_v1.docx"]);
        // A pattern the user typed is refused, wherever it stands and whatever is beside it.
        for typed in [
            "content:/.*/",
            "forg* OR content:/.*/",
            "content:/.*/ OR forg*",
            "forg* OR (content:/.*/)",
            "forg* OR -content:/.*/",
            "forg* OR content:'absent ' OR content:/.*/ OR 'missing'",
        ] {
            assert!(search(query(typed, &["/W"], 10)).is_err(), "{typed}");
        }
        // Escapes, boosts and field groups are the parser's own.
        assert_eq!(find("forg*^2"), ["c.txt"]);
        assert_eq!(
            find("content:(forg* OR budg*)"),
            ["a.txt", "b.txt", "c.txt"]
        );
        assert_eq!(find("bud\\*"), none);
        assert_eq!(
            find("-report_OR_*.pdf -budg* -forg* -'x OR what'"),
            ["plan_v1.docx", "what.txt"]
        );
        assert_eq!(find("-OR* -x ext:docx"), ["plan_v1.docx"]);
        assert_eq!(find("-OR* -budg* -forg* -what"), ["plan_v1.docx"]);
        // A name that literally starts with the pattern gets no special treatment.
        add_typed("/W/*.pdf.bak", "bak", "x", 8);
        // Letters whose case forms are not one-to-one.
        add_typed(
            "/W/STRA\u{1E9E}E.md",
            "md",
            "\u{39B}\u{39F}\u{393}\u{39F}\u{3A3}",
            9,
        );
        commit().unwrap();
        assert_eq!(find("*.pdf"), ["Budgets 2026.PDF"]);
        assert_eq!(find("stra\u{DF}*.md").len(), 1);
        assert_eq!(find("*\u{3B3}\u{3BF}\u{3C3}").len(), 1);
        assert_eq!(find("*\u{393}\u{39F}\u{3A3}").len(), 1);
        // Too little to go on fails instead of matching much of the index.
        for bad in ["b*", "*?*", "-b*"] {
            assert!(search(query(bad, &["/W"], 10)).is_err(), "{bad}");
        }
    }

    #[test]
    fn exact_matches_rank_before_partial_ones() {
        let _guard = crate::TEST_MUTEX.lock().unwrap();
        let dir = tempdir().unwrap();
        init_index(dir.path().to_str().unwrap()).unwrap();
        // Old file containing the exact word; newer files that only start with it, one of them with
        // a name that would score highly through the name prefix.
        add_named("/D/q3.txt", "the quarterly report is attached", 1);
        add_named("/D/reporting.txt", "unrelated words", 50);
        add_named("/D/reportage.txt", "reportage reportage reportage", 60);
        commit().unwrap();

        let rel = |limit| {
            names(
                "report",
                SearchDomain::Both,
                &[],
                limit,
                SearchSort::Relevance,
            )
        };
        assert_eq!(rel(1), ["q3.txt"]);
        let all = rel(5);
        assert_eq!(all.len(), 3);
        assert_eq!(all[0], "q3.txt");
        // A date sort orders exact and partial matches together by date.
        assert_eq!(
            names("report", SearchDomain::Both, &[], 5, SearchSort::Modified)[0],
            "reportage.txt"
        );
    }

    #[test]
    fn partial_matching_respects_the_folder_filter_before_the_limit() {
        let _guard = crate::TEST_MUTEX.lock().unwrap();
        let dir = tempdir().unwrap();
        init_index(dir.path().to_str().unwrap()).unwrap();
        for i in 0..20 {
            add_named(
                &format!("/Archive/budgeting{i}.txt"),
                "budgeting budgeting",
                100 + i,
            );
        }
        add_named("/Work/plan.txt", "budgeting", 1);
        commit().unwrap();
        assert_eq!(
            names(
                "budg",
                SearchDomain::Both,
                &["/Work"],
                1,
                SearchSort::Relevance
            ),
            ["plan.txt"]
        );
    }

    #[test]
    fn only_plain_queries_expand_their_last_word() {
        for q in [
            "budg",
            "blood press",
            "ext:docx proto",
            "name_raw:x budg",
            "Ärzt",
        ] {
            assert!(prefix_parts(q).is_some(), "{q}");
        }
        assert_eq!(
            prefix_parts("ext:docx proto"),
            Some(("ext:docx".into(), "proto".into()))
        );
        for q in [
            "foo OR bar",
            "ext:doc OR ext:docx proto",
            "NOT bar",
            "foo AND bar",
            "\"blood pre\"",
            "+abc",
            "-abc def",
            "abc*",
            "abc^2",
            "abc~1",
            "mtime:>=100",
            "report ext:docx",
            "abc ",
            "(abc)",
            "a\\ bc",
            "size:[1 TO 5] abc",
            "",
        ] {
            assert!(prefix_parts(q).is_none(), "{q}");
        }
    }

    #[test]
    fn the_budget_is_shared_between_name_and_text() {
        let _guard = crate::TEST_MUTEX.lock().unwrap();
        let dir = tempdir().unwrap();
        init_index(dir.path().to_str().unwrap()).unwrap();
        // 600 distinct "kap…" name words and 600 distinct "kap…" text words: each fits alone,
        // together they exceed 1,000, so text expansion is dropped after names use 600.
        for i in 0..600 {
            add_named(&format!("/D/kapn{i:04}.txt"), "unrelated", i as i64);
            add_named(&format!("/D/t{i}.txt"), &format!("kapt{i:04}"), i as i64);
        }
        commit().unwrap();
        let text_only = |scope| {
            names("kap", scope, &[], 2000, SearchSort::Relevance)
                .into_iter()
                .filter(|n| n.starts_with('t'))
                .count()
        };
        assert_eq!(text_only(SearchDomain::Content), 600);
        assert_eq!(text_only(SearchDomain::Both), 0);
    }

    #[test]
    fn expansion_has_a_query_wide_budget() {
        let _guard = crate::TEST_MUTEX.lock().unwrap();
        let dir = tempdir().unwrap();
        init_index(dir.path().to_str().unwrap()).unwrap();
        // 1,100 distinct "zeta…" words spread over three segments, each segment under the budget.
        for batch in 0..3 {
            for i in 0..367 {
                let n = batch * 367 + i;
                add_named(&format!("/D/f{n}.txt"), &format!("zeta{n:05}"), n as i64);
            }
            commit().unwrap();
        }
        add_named("/D/zetaplan.txt", "unrelated", 1);
        commit().unwrap();
        // Text expansion exceeds the budget and is left out; the name still expands.
        assert!(names("zet", SearchDomain::Content, &[], 10, SearchSort::Relevance).is_empty());
        assert_eq!(
            names("zet", SearchDomain::Both, &[], 10, SearchSort::Relevance),
            ["zetaplan.txt"]
        );
        // With every term set over budget, an exact name match still ranks before a raw-name prefix.
        add_named("/D/zet.txt", "unrelated", 1);
        for i in 0..1100 {
            add_named(&format!("/N/zet{i:05}x.txt"), "unrelated", 1_000 + i);
        }
        commit().unwrap();
        assert_eq!(
            names("zet", SearchDomain::Name, &[], 1, SearchSort::Relevance),
            ["zet.txt"]
        );
        // Raw-name prefix matches still follow it (case-sensitive start of the file name).
        let more = names("zet", SearchDomain::Name, &[], 3, SearchSort::Relevance);
        assert_eq!(more.len(), 3);
        assert_eq!(more[0], "zet.txt");
        assert!(more[1..].iter().all(|n| n.starts_with("zet0")), "{more:?}");
        // A complete word still matches exactly.
        assert_eq!(
            names(
                "zeta00007",
                SearchDomain::Content,
                &[],
                10,
                SearchSort::Relevance
            ),
            ["f7.txt"]
        );
    }
}
