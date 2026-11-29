use crate::indexer;
use anyhow::{Context, Result};
use globset::{GlobBuilder, GlobMatcher};
use regex::escape;
use std::cmp::Ordering;
use tantivy::collector::TopDocs;
use tantivy::query::{BooleanQuery, BoostQuery, ConstScoreQuery, Occur, Query, QueryParser, RegexQuery};
use tantivy::schema::{Field, TantivyDocument, Value};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SearchDomain {
    Name,
    Content,
    Both,
}

impl Default for SearchDomain {
    fn default() -> Self {
        SearchDomain::Both
    }
}

#[derive(Debug, Clone)]
pub struct SearchQuery {
    pub term: String,
    pub search_in: SearchDomain,
    pub path_glob: Option<String>,
    /// When non-empty, only documents under one of these folders are ranked and returned. The
    /// filter is part of the query, so `limit` counts eligible documents only.
    pub roots: Vec<String>,
    pub limit: usize,
}

impl Default for SearchQuery {
    fn default() -> Self {
        SearchQuery {
            term: String::new(),
            search_in: SearchDomain::Both,
            path_glob: None,
            roots: Vec::new(),
            limit: 50,
        }
    }
}

#[derive(Debug, Clone, Default)]
pub struct SearchHit {
    pub path: String,
    pub name: String,
    pub score: f32,
    pub modified_at: Option<i64>,
    pub size: Option<u64>,
}

pub fn search(query: SearchQuery) -> Result<Vec<SearchHit>> {
    let trimmed = query.term.trim();
    if trimmed.is_empty() {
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

    let parsed_query = parser
        .parse_query(trimmed)
        .with_context(|| format!("failed to parse search query: {}", trimmed))?;

    let mut subqueries: Vec<(Occur, Box<dyn Query>)> = Vec::new();
    let main_query: Box<dyn Query> =
        if matches!(query.search_in, SearchDomain::Name | SearchDomain::Both) {
            Box::new(BoostQuery::new(parsed_query, 1.5))
        } else {
            parsed_query
        };
    subqueries.push((Occur::Should, main_query));

    if matches!(query.search_in, SearchDomain::Name | SearchDomain::Both)
        && !trimmed.is_empty()
        && !trimmed.contains(char::is_whitespace)
    {
        // Tantivy regexes always match the whole term and reject `^`/`$` anchors.
        let escaped = escape(trimmed);
        let pattern = format!("{}(.|\n)*", escaped);
        if let Ok(regex_query) = RegexQuery::from_pattern(&pattern, fields.name_raw) {
            let boosted = BoostQuery::new(Box::new(regex_query), 3.0);
            subqueries.push((Occur::Should, Box::new(boosted)));
        }
    }

    let combined: Box<dyn Query> = if subqueries.len() == 1 {
        subqueries.into_iter().next().unwrap().1
    } else {
        Box::new(BooleanQuery::new(subqueries))
    };
    let combined: Box<dyn Query> = match root_filter(&query.roots, fields.path)? {
        Some(filter) => Box::new(BooleanQuery::new(vec![
            (Occur::Must, combined),
            (Occur::Must, filter),
        ])),
        None => combined,
    };

    let searcher = reader.searcher();
    let top_docs = searcher
        .search(&combined, &TopDocs::with_limit(query.limit.max(1)).order_by_score())
        .context("tantivy search execution failed")?;

    let glob_matcher = build_glob_matcher(query.path_glob.as_deref())?;

    let mut hits = Vec::with_capacity(top_docs.len());
    for (score, address) in top_docs {
        let doc = searcher
            .doc(address)
            .context("failed to fetch stored document")?;

        let path = field_text(&doc, fields.path)
            .unwrap_or_default()
            .to_string();
        if let Some(ref matcher) = glob_matcher {
            if !matcher.is_match(&path) {
                continue;
            }
        }

        let name = field_text(&doc, fields.name)
            .unwrap_or_default()
            .to_string();
        let modified_at = field_i64(&doc, fields.mtime);
        let size = field_u64(&doc, fields.size);

        hits.push(SearchHit {
            path,
            name,
            score,
            modified_at,
            size,
        });
    }

    hits.sort_by(|a, b| {
        b.score
            .partial_cmp(&a.score)
            .unwrap_or(Ordering::Equal)
            .then_with(|| b.modified_at.unwrap_or(0).cmp(&a.modified_at.unwrap_or(0)))
    });

    Ok(hits)
}

/// Matches documents whose `path` term is a root or lies below it. `path` is indexed as one raw
/// term, and Tantivy regexes match the whole term, so no anchors are used. `(.|\n)` lets the suffix
/// cross line feeds, which are legal in macOS file names.
fn root_filter(roots: &[String], path_field: Field) -> Result<Option<Box<dyn Query>>> {
    let mut clauses: Vec<(Occur, Box<dyn Query>)> = Vec::new();
    for raw in roots {
        // Fail closed on anything that is not an absolute path; "" must not widen to "/".
        anyhow::ensure!(raw.starts_with('/'), "root filter needs absolute paths, got {raw:?}");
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
    use super::{search, SearchDomain, SearchHit, SearchQuery};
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
        assert_eq!(search(query("plan", &["/Work/plan.txt"], 10)).unwrap().len(), 1);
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
        let order = |hits: &[SearchHit]| hits.iter().map(|h| (h.path.clone(), h.score)).collect::<Vec<_>>();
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
}
