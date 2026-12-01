use crate::scanner::FileMeta;
use crate::schema::build_schema;
use anyhow::{anyhow, Context, Result};
use once_cell::sync::Lazy;
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use tantivy::collector::{Count, TopDocs};
use tantivy::directory::MmapDirectory;
use tantivy::merge_policy::LogMergePolicy;
use tantivy::query::TermQuery;
use tantivy::schema::{Field, IndexRecordOption, Schema, TantivyDocument, Value};
use tantivy::{DocAddress, Index, IndexReader, IndexWriter, Term};

const DEFAULT_WRITER_MEM_BYTES: usize = 384 * 1024 * 1024;
const DEFAULT_WRITER_THREADS: usize = 0; // will be replaced with num_cpus at runtime

/// Stored `change_token` of a document that has its name but not yet its text. Such a document
/// never matches a file's metadata, so the next text pass always rewrites it.
pub const NAME_PENDING_TOKEN: u64 = u64::MAX;

#[derive(Debug, Clone, Copy)]
pub struct IndexSettings {
    pub writer_threads: usize,
    pub writer_heap_bytes: usize,
}

impl Default for IndexSettings {
    fn default() -> Self {
        Self {
            writer_threads: DEFAULT_WRITER_THREADS,
            writer_heap_bytes: DEFAULT_WRITER_MEM_BYTES,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IndexUpdate {
    Added,
    Updated,
    Skipped,
}

#[derive(Clone)]
pub(crate) struct IndexFields {
    pub path: Field,
    pub name: Field,
    pub name_raw: Field,
    pub ext: Field,
    pub identity: Field,
    pub mtime: Field,
    pub created: Field,
    pub added: Field,
    pub size: Field,
    pub inode: Field,
    pub dev: Field,
    pub change_token: Field,
    pub content: Field,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IndexedDocument {
    pub path: String,
    pub mtime: i64,
    pub size: u64,
    pub change_token: u64,
}

impl IndexedDocument {
    pub fn from_meta(meta: &FileMeta) -> Self {
        Self {
            path: meta.path.clone(),
            mtime: meta.modified_at,
            size: meta.size,
            change_token: meta.change_token,
        }
    }

    pub fn matches_meta(&self, meta: &FileMeta) -> bool {
        self.change_token != NAME_PENDING_TOKEN
            && self.mtime == meta.modified_at
            && self.size == meta.size
            && self.path == meta.path
            && self.change_token == meta.change_token
    }
}

struct IndexHandle {
    index: Index,
    reader: IndexReader,
    writer: Mutex<IndexWriter>,
    fields: IndexFields,
    /// True while adds or deletes are staged since the last commit or rollback.
    staged: AtomicBool,
    /// Identities with a document staged since the last commit or rollback. Read and written
    /// only while holding `writer`.
    staged_ids: Mutex<HashSet<String>>,
    /// True when a commit succeeded but the reader could not be reloaded, so the reader does not
    /// show every committed document yet.
    reload_pending: AtomicBool,
}

static INDEX_STATE: Lazy<RwLock<Option<Arc<IndexHandle>>>> = Lazy::new(|| RwLock::new(None));
static INDEX_SETTINGS: Lazy<RwLock<IndexSettings>> =
    Lazy::new(|| RwLock::new(IndexSettings::default()));

pub fn configure(settings: IndexSettings) {
    let mut guard = INDEX_SETTINGS.write().unwrap();
    *guard = settings;
}

pub fn init_index(path: &str) -> Result<()> {
    let schema = build_schema();
    let path = Path::new(path);
    fs::create_dir_all(path)
        .with_context(|| format!("failed creating index directory: {}", path.display()))?;

    let directory = MmapDirectory::open(path)
        .with_context(|| format!("failed opening mmap directory: {}", path.display()))?;
    let index = Index::open_or_create(directory, schema.clone()).context(
        "failed to open or create the index; an index written by an older version (different \
         schema) must be deleted and rebuilt",
    )?;

    let reader = index.reader().context("failed to create tantivy reader")?;

    let settings = current_settings();
    let threads = if settings.writer_threads == 0 {
        num_cpus::get().max(1)
    } else {
        settings.writer_threads.max(1)
    };
    let writer = index
        .writer_with_num_threads(threads, settings.writer_heap_bytes.max(16 * 1024 * 1024))
        .context("failed to create tantivy writer")?;

    let mut merge_policy = LogMergePolicy::default();
    merge_policy.set_level_log_size(1.2);
    writer.set_merge_policy(Box::new(merge_policy));

    let fields = IndexFields {
        path: field(&schema, "path")?,
        name: field(&schema, "name")?,
        name_raw: field(&schema, "name_raw")?,
        ext: field(&schema, "ext")?,
        identity: field(&schema, "identity")?,
        mtime: field(&schema, "mtime")?,
        created: field(&schema, "created")?,
        added: field(&schema, "added")?,
        size: field(&schema, "size")?,
        inode: field(&schema, "inode")?,
        dev: field(&schema, "dev")?,
        change_token: field(&schema, "change_token")?,
        content: field(&schema, "content")?,
    };

    let handle = Arc::new(IndexHandle {
        index,
        reader,
        writer: Mutex::new(writer),
        fields,
        staged: AtomicBool::new(false),
        staged_ids: Mutex::new(HashSet::new()),
        reload_pending: AtomicBool::new(false),
    });

    let mut guard = INDEX_STATE.write().unwrap();
    *guard = Some(handle);

    Ok(())
}

pub fn add_or_update_file(
    meta: FileMeta,
    content_opt: Option<String>,
    force_reindex: bool,
) -> Result<IndexUpdate> {
    let handle = index_handle()?;
    let identity = meta.identity();

    let mut update = IndexUpdate::Added;

    if !force_reindex {
        if let Some(existing) = find_existing(&handle, &identity)? {
            if existing.matches_meta(&meta) {
                return Ok(IndexUpdate::Skipped);
            }
            update = IndexUpdate::Updated;
        }
    }

    let writer = handle.writer.lock().expect("index writer mutex poisoned");
    stage_document(&handle, &writer, meta, identity, content_opt)?;
    Ok(update)
}

/// Replaces any document with this identity by one built from `meta` (and `content`), staged
/// until the next commit. The caller holds the writer lock (`writer`).
fn stage_document(
    handle: &IndexHandle,
    writer: &IndexWriter,
    meta: FileMeta,
    identity: String,
    content_opt: Option<String>,
) -> Result<()> {
    handle.staged.store(true, Ordering::SeqCst);
    handle
        .staged_ids
        .lock()
        .expect("staged ids mutex poisoned")
        .insert(identity.clone());

    let identity_term = Term::from_field_text(handle.fields.identity, &identity);
    writer.delete_term(identity_term);

    let mut doc = TantivyDocument::new();
    doc.add_text(handle.fields.path, meta.path.clone());
    doc.add_text(handle.fields.name, meta.name.clone());
    doc.add_text(handle.fields.name_raw, meta.name);
    if let Some(ext) = meta.ext.clone() {
        doc.add_text(handle.fields.ext, ext);
    }
    doc.add_text(handle.fields.identity, identity);
    doc.add_i64(handle.fields.mtime, meta.modified_at);
    if let Some(created) = meta.created_at {
        doc.add_i64(handle.fields.created, created);
    }
    if let Some(added) = meta.added_at {
        doc.add_i64(handle.fields.added, added);
    }
    doc.add_u64(handle.fields.size, meta.size);
    doc.add_u64(handle.fields.inode, meta.inode);
    doc.add_u64(handle.fields.dev, meta.dev);
    doc.add_u64(handle.fields.change_token, meta.change_token);
    if let Some(content) = content_opt {
        if !content.is_empty() {
            doc.add_text(handle.fields.content, content);
        }
    }

    writer
        .add_document(doc)
        .context("failed adding document to index")?;
    Ok(())
}

/// Stages a name-only document marked "text pending" when the index has no committed document
/// for this file. Returns whether one was staged. An existing document (with its text) is left
/// alone; the text pass updates it.
pub fn add_name_if_absent(mut meta: FileMeta) -> Result<bool> {
    let handle = index_handle()?;
    let identity = meta.identity();
    // Held from the presence check to the staging, so no commit or other write for this file
    // can land in between.
    let writer = handle.writer.lock().expect("index writer mutex poisoned");
    // A reader behind the last commit could miss a committed document and let a pending name
    // replace its text, so it must catch up first.
    if handle.reload_pending.load(Ordering::SeqCst) {
        handle
            .reader
            .reload()
            .context("failed to reload index reader")?;
        handle.reload_pending.store(false, Ordering::SeqCst);
    }
    // A presence check: `Count` needs no scores and reads no stored fields.
    let term = Term::from_field_text(handle.fields.identity, &identity);
    let found = handle
        .reader
        .searcher()
        .search(&TermQuery::new(term, IndexRecordOption::Basic), &Count)
        .context("presence query failed")?;
    // A document staged but not yet committed (with text, possibly) also counts as present.
    let staged = handle
        .staged_ids
        .lock()
        .expect("staged ids mutex poisoned")
        .contains(&identity);
    if found > 0 || staged {
        return Ok(false);
    }
    meta.change_token = NAME_PENDING_TOKEN;
    stage_document(&handle, &writer, meta, identity, None)?;
    Ok(true)
}

pub fn should_reindex(meta: &FileMeta) -> Result<bool> {
    let handle = index_handle()?;
    let identity = meta.identity();

    if let Some(existing) = find_existing(&handle, &identity)? {
        Ok(!existing.matches_meta(meta))
    } else {
        Ok(true)
    }
}

pub fn commit() -> Result<()> {
    let handle = index_handle()?;
    // The reader is refreshed under the writer lock too, so a name write never checks presence
    // against a reader older than the last commit.
    let mut writer = handle.writer.lock().expect("index writer mutex poisoned");
    writer.commit().context("tantivy commit failed")?;
    handle.staged.store(false, Ordering::SeqCst);
    handle
        .staged_ids
        .lock()
        .expect("staged ids mutex poisoned")
        .clear();
    if let Err(err) = handle.reader.reload() {
        handle.reload_pending.store(true, Ordering::SeqCst);
        return Err(err).context("failed to reload index reader");
    }
    handle.reload_pending.store(false, Ordering::SeqCst);
    Ok(())
}

/// Discards every add and delete staged since the last commit. A no-op when nothing is staged
/// or no index is open, so it does not restart the writer's threads needlessly.
pub fn rollback() -> Result<()> {
    let Ok(handle) = index_handle() else {
        return Ok(());
    };
    let mut writer = handle.writer.lock().expect("index writer mutex poisoned");
    if !handle.staged.load(Ordering::SeqCst) {
        return Ok(());
    }
    writer.rollback().context("tantivy rollback failed")?;
    handle.staged.store(false, Ordering::SeqCst);
    handle
        .staged_ids
        .lock()
        .expect("staged ids mutex poisoned")
        .clear();
    Ok(())
}

/// Paths of all indexed documents at `root` or below it (component boundary; `/` covers all).
pub fn indexed_paths_under(root: &str) -> Result<Vec<String>> {
    anyhow::ensure!(root.starts_with('/'), "root must be an absolute path");
    let trimmed = root.trim_end_matches('/');
    let prefix = format!("{trimmed}/");
    let handle = index_handle()?;
    let searcher = handle.reader.searcher();
    let mut paths = Vec::new();
    for (segment_ord, segment_reader) in searcher.segment_readers().iter().enumerate() {
        for doc_id in segment_reader.doc_ids_alive() {
            let address = DocAddress {
                segment_ord: segment_ord as u32,
                doc_id,
            };
            let doc: TantivyDocument = searcher.doc(address).context("failed to read document")?;
            if let Some(path) = doc.get_first(handle.fields.path).and_then(|v| v.as_str()) {
                if trimmed.is_empty() || path == trimmed || path.starts_with(&prefix) {
                    paths.push(path.to_string());
                }
            }
        }
    }
    Ok(paths)
}

/// Deletes every document whose stored path is exactly `path`, whatever its identity. Takes
/// effect on commit.
pub fn remove_path(path: &str) -> Result<()> {
    let handle = index_handle()?;
    let writer = handle.writer.lock().expect("index writer mutex poisoned");
    handle.staged.store(true, Ordering::SeqCst);
    writer.delete_term(Term::from_field_text(handle.fields.path, path));
    Ok(())
}

pub fn close() {
    let mut guard = INDEX_STATE.write().unwrap();
    *guard = None;
}

fn index_handle() -> Result<Arc<IndexHandle>> {
    INDEX_STATE
        .read()
        .unwrap()
        .clone()
        .context("index not initialized")
}

fn field(schema: &Schema, name: &str) -> Result<Field> {
    schema
        .get_field(name)
        .with_context(|| format!("schema missing expected field: {}", name))
}

/// The index, reader and fields from one handle, so a search never mixes parts of an index that
/// was closed and reopened between calls.
pub(crate) fn snapshot() -> Result<(Index, IndexReader, IndexFields)> {
    let handle = index_handle()?;
    Ok((
        handle.index.clone(),
        handle.reader.clone(),
        handle.fields.clone(),
    ))
}

fn extract_indexed_document(
    doc: &TantivyDocument,
    fields: &IndexFields,
) -> Result<IndexedDocument> {
    let path = doc
        .get_first(fields.path)
        .and_then(|value| value.as_str())
        .ok_or_else(|| anyhow!("existing document missing path"))?
        .to_string();

    let mtime = doc
        .get_first(fields.mtime)
        .and_then(|value| value.as_i64())
        .ok_or_else(|| anyhow!("existing document missing mtime"))?;

    let size = doc
        .get_first(fields.size)
        .and_then(|value| value.as_u64())
        .ok_or_else(|| anyhow!("existing document missing size"))?;

    let change_token = doc
        .get_first(fields.change_token)
        .and_then(|value| value.as_u64())
        .unwrap_or(0);

    Ok(IndexedDocument {
        path,
        mtime,
        size,
        change_token,
    })
}

fn find_existing(handle: &IndexHandle, identity: &str) -> Result<Option<IndexedDocument>> {
    let searcher = handle.reader.searcher();
    let term = Term::from_field_text(handle.fields.identity, identity);
    let query = TermQuery::new(term, IndexRecordOption::Basic);
    let top_docs = searcher
        .search(&query, &TopDocs::with_limit(1).order_by_score())
        .context("term query failed")?;

    let Some((_score, address)) = top_docs.into_iter().next() else {
        return Ok(None);
    };

    let doc: TantivyDocument = searcher
        .doc(address)
        .context("failed to fetch existing doc")?;

    let existing = extract_indexed_document(&doc, &handle.fields)?;
    Ok(Some(existing))
}

pub fn load_index_state() -> Result<HashMap<String, IndexedDocument>> {
    let handle = index_handle()?;
    let searcher = handle.reader.searcher();
    let mut state = HashMap::new();

    for (segment_ord, segment_reader) in searcher.segment_readers().iter().enumerate() {
        for doc_id in segment_reader.doc_ids_alive() {
            let address = DocAddress {
                segment_ord: segment_ord as u32,
                doc_id,
            };
            let doc: TantivyDocument = searcher.doc(address).with_context(|| {
                format!(
                    "failed to fetch existing doc for segment {} doc {}",
                    segment_ord, doc_id
                )
            })?;

            let identity = doc
                .get_first(handle.fields.identity)
                .and_then(|value| value.as_str())
                .ok_or_else(|| anyhow!("indexed document missing identity"))?
                .to_string();

            let metadata = extract_indexed_document(&doc, &handle.fields)?;
            state.insert(identity, metadata);
        }
    }

    Ok(state)
}

fn current_settings() -> IndexSettings {
    *INDEX_SETTINGS.read().unwrap()
}

#[cfg(test)]
mod tests {
    use super::{
        add_name_if_absent, add_or_update_file, commit, indexed_paths_under, init_index,
        remove_path, rollback, should_reindex, IndexUpdate,
    };
    use crate::scanner::FileMeta;
    use tempfile::tempdir;

    #[test]
    fn initializes_and_writes_documents() {
        let _guard = crate::TEST_MUTEX.lock().unwrap();
        let dir = tempdir().unwrap();
        init_index(dir.path().to_str().unwrap()).unwrap();

        let meta = FileMeta {
            path: dir.path().join("file.txt").to_string_lossy().to_string(),
            name: "file.txt".into(),
            ext: Some("txt".into()),
            modified_at: 123,
            size: 42,
            inode: 1,
            dev: 1,
            change_token: 0,
            ..FileMeta::default()
        };

        assert!(matches!(
            add_or_update_file(meta, Some("hello world".into()), false).unwrap(),
            IndexUpdate::Added
        ));
        commit().unwrap();

        let reader = super::snapshot().unwrap().1;
        reader.reload().unwrap();
        let searcher = reader.searcher();
        assert_eq!(searcher.num_docs(), 1);
    }

    fn path_meta(path: &str, mtime: i64, size: u64, token: u64) -> FileMeta {
        FileMeta {
            path: path.into(),
            name: path.rsplit('/').next().unwrap().into(),
            ext: Some("txt".into()),
            modified_at: mtime,
            size,
            inode: 0,
            dev: 0,
            change_token: token,
            ..FileMeta::default()
        }
    }

    #[test]
    fn change_token_detects_same_second_edits() {
        let _guard = crate::TEST_MUTEX.lock().unwrap();
        let dir = tempfile::tempdir().unwrap();
        init_index(dir.path().to_str().unwrap()).unwrap();

        add_or_update_file(
            path_meta("/Work/a.txt", 100, 5, 7),
            Some("first".into()),
            false,
        )
        .unwrap();
        commit().unwrap();
        // Same second, same size, same token: unchanged.
        assert!(!should_reindex(&path_meta("/Work/a.txt", 100, 5, 7)).unwrap());
        // Same second and size, different token (sub-second edit or replacement): changed.
        assert!(should_reindex(&path_meta("/Work/a.txt", 100, 5, 8)).unwrap());
    }

    #[test]
    fn older_schema_index_fails_with_rebuild_hint() {
        let _guard = crate::TEST_MUTEX.lock().unwrap();
        let dir = tempfile::tempdir().unwrap();
        // An index written without the change_token field, as an older version would have.
        let mut builder = tantivy::schema::SchemaBuilder::default();
        builder.add_text_field("path", tantivy::schema::STRING | tantivy::schema::STORED);
        tantivy::Index::create_in_dir(dir.path(), builder.build()).unwrap();
        let err = init_index(dir.path().to_str().unwrap()).unwrap_err();
        assert!(format!("{err:#}").contains("rebuilt"), "{err:#}");
    }

    #[test]
    fn remove_path_covers_inode_identities() {
        let _guard = crate::TEST_MUTEX.lock().unwrap();
        let dir = tempfile::tempdir().unwrap();
        init_index(dir.path().to_str().unwrap()).unwrap();
        let mut meta = path_meta("/Work/inode.txt", 1, 1, 1);
        meta.inode = 42;
        meta.dev = 7;
        add_or_update_file(meta, Some("x".into()), false).unwrap();
        commit().unwrap();
        remove_path("/Work/inode.txt").unwrap();
        commit().unwrap();
        assert!(indexed_paths_under("/Work").unwrap().is_empty());
    }

    #[test]
    fn vanished_paths_can_be_listed_and_removed() {
        let _guard = crate::TEST_MUTEX.lock().unwrap();
        let dir = tempfile::tempdir().unwrap();
        init_index(dir.path().to_str().unwrap()).unwrap();

        for path in [
            "/Work/old-name.txt",
            "/Work/keep.txt",
            "/WorkArchive/other.txt",
        ] {
            add_or_update_file(path_meta(path, 1, 1, 1), Some("x".into()), false).unwrap();
        }
        commit().unwrap();
        let mut under = indexed_paths_under("/Work").unwrap();
        under.sort();
        assert_eq!(under, vec!["/Work/keep.txt", "/Work/old-name.txt"]);

        // A rename: the new path is indexed, the old one removed.
        add_or_update_file(
            path_meta("/Work/new-name.txt", 1, 1, 1),
            Some("x".into()),
            false,
        )
        .unwrap();
        remove_path("/Work/old-name.txt").unwrap();
        commit().unwrap();
        let mut after = indexed_paths_under("/Work/").unwrap();
        after.sort();
        assert_eq!(after, vec!["/Work/keep.txt", "/Work/new-name.txt"]);
        assert_eq!(indexed_paths_under("/").unwrap().len(), 3);
        assert!(indexed_paths_under("Work").is_err());
    }
    #[test]
    fn pending_name_is_added_only_when_absent_and_always_reindexes() {
        let _guard = crate::TEST_MUTEX.lock().unwrap();
        let dir = tempfile::tempdir().unwrap();
        init_index(dir.path().to_str().unwrap()).unwrap();

        // An indexed file keeps its document (and text).
        add_or_update_file(
            path_meta("/Work/old.txt", 100, 5, 7),
            Some("kept text".into()),
            false,
        )
        .unwrap();
        commit().unwrap();
        assert!(!add_name_if_absent(path_meta("/Work/old.txt", 200, 9, 8)).unwrap());

        // A new file gets a pending name, which never counts as up to date.
        assert!(add_name_if_absent(path_meta("/Work/new.txt", 100, 5, 7)).unwrap());
        commit().unwrap();
        let mut paths = indexed_paths_under("/Work").unwrap();
        paths.sort();
        assert_eq!(paths, vec!["/Work/new.txt", "/Work/old.txt"]);
        assert!(should_reindex(&path_meta("/Work/new.txt", 100, 5, 7)).unwrap());
        assert!(!add_name_if_absent(path_meta("/Work/new.txt", 100, 5, 7)).unwrap());

        // A staged (uncommitted) document counts as present, so its text is never replaced.
        add_or_update_file(
            path_meta("/Work/fresh.txt", 1, 1, 1),
            Some("text".into()),
            false,
        )
        .unwrap();
        assert!(!add_name_if_absent(path_meta("/Work/fresh.txt", 1, 1, 1)).unwrap());
        commit().unwrap();
        assert!(!should_reindex(&path_meta("/Work/fresh.txt", 1, 1, 1)).unwrap());
        remove_path("/Work/fresh.txt").unwrap();
        commit().unwrap();

        // A deleted document no longer counts as present.
        add_or_update_file(path_meta("/Work/gone.txt", 1, 1, 1), None, false).unwrap();
        commit().unwrap();
        remove_path("/Work/gone.txt").unwrap();
        commit().unwrap();
        assert!(add_name_if_absent(path_meta("/Work/gone.txt", 1, 1, 1)).unwrap());
        rollback().unwrap();
        commit().unwrap();

        // A normal write replaces the pending document, after which the file is up to date.
        assert!(matches!(
            add_or_update_file(
                path_meta("/Work/new.txt", 100, 5, 7),
                Some("body".into()),
                false
            )
            .unwrap(),
            IndexUpdate::Updated
        ));
        commit().unwrap();
        assert!(!should_reindex(&path_meta("/Work/new.txt", 100, 5, 7)).unwrap());
        assert_eq!(indexed_paths_under("/Work").unwrap().len(), 2);
        assert!(!should_reindex(&path_meta("/Work/old.txt", 100, 5, 7)).unwrap());
    }

    #[test]
    fn rollback_discards_staged_adds_and_deletes_only() {
        let _guard = crate::TEST_MUTEX.lock().unwrap();
        let dir = tempfile::tempdir().unwrap();
        init_index(dir.path().to_str().unwrap()).unwrap();

        add_or_update_file(
            path_meta("/Work/kept.txt", 1, 1, 1),
            Some("x".into()),
            false,
        )
        .unwrap();
        commit().unwrap();

        add_or_update_file(path_meta("/Work/staged.txt", 1, 1, 1), None, false).unwrap();
        add_name_if_absent(path_meta("/Work/pending.txt", 1, 1, 1)).unwrap();
        remove_path("/Work/kept.txt").unwrap();
        rollback().unwrap();
        commit().unwrap();
        assert_eq!(
            indexed_paths_under("/Work").unwrap(),
            vec!["/Work/kept.txt"]
        );

        // With nothing staged, or no index open, a rollback does nothing and succeeds.
        rollback().unwrap();
        assert_eq!(
            indexed_paths_under("/Work").unwrap(),
            vec!["/Work/kept.txt"]
        );

        // The writer still works after a rollback.
        add_or_update_file(path_meta("/Work/after.txt", 1, 1, 1), None, false).unwrap();
        commit().unwrap();
        assert_eq!(indexed_paths_under("/Work").unwrap().len(), 2);
    }
}
