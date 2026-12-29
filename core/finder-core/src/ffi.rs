use crate::query::{SearchDomain, SearchQuery, SearchSort};
use crate::{add_or_update_file, close_index, commit, init_index, search, FileMeta, IndexUpdate};
use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_int};
use std::ptr;

#[repr(C)]
pub struct FCFileMeta {
    pub path: *const c_char,
    pub name: *const c_char,
    pub ext: *const c_char,
    pub mtime: i64,
    pub size: u64,
    pub inode: u64,
    pub dev: u64,
    /// Opaque file-version token (0 when unknown); compared on reindex, not part of the identity.
    pub change_token: u64,
    /// Creation date and Date Added in seconds since 1970; `FC_DATE_UNKNOWN` when unknown.
    pub created: i64,
    pub added: i64,
}

/// Wire value for a date that is not known.
pub const FC_DATE_UNKNOWN: i64 = i64::MIN;

/// Layout version of the structs below. Bump it whenever a struct or the meaning of a field
/// changes, and keep `FC_ABI_VERSION` in finder_core.h in step; Swift refuses a mismatch.
pub const FC_ABI_VERSION: u32 = 3;

#[no_mangle]
pub extern "C" fn fc_abi_version() -> u32 {
    FC_ABI_VERSION
}

fn date_from_ffi(value: i64) -> Option<i64> {
    (value != FC_DATE_UNKNOWN).then_some(value)
}

fn date_to_ffi(value: Option<i64>) -> i64 {
    value.unwrap_or(FC_DATE_UNKNOWN)
}

#[repr(C)]
pub struct FCQuery {
    pub q: *const c_char,
    pub glob: *const c_char,
    pub scope: c_int,
    pub limit: c_int,
    /// Folders to search within. `roots_count == 0` means no folder filter; a positive count needs
    /// a non-null array of that many strings.
    pub roots: *const *const c_char,
    pub roots_count: c_int,
    /// 0 relevance, 1 modified, 2 created, 3 added; anything else fails the search.
    pub sort: c_int,
    /// 0 newest first, 1 oldest first (date sorts only); anything else fails the search.
    pub ascending: c_int,
    /// File extensions to keep (ASCII letters and digits, any case), under the same count rules as
    /// `roots`. With an empty `q`, every file of these types matches.
    pub exts: *const *const c_char,
    pub exts_count: c_int,
}

#[repr(C)]
pub struct FCHit {
    pub path: *mut c_char,
    pub name: *mut c_char,
    pub mtime: i64,
    pub size: u64,
    pub score: f32,
    /// `FC_DATE_UNKNOWN` when unknown.
    pub created: i64,
    pub added: i64,
}

#[repr(C)]
pub struct FCResults {
    pub hits: *mut FCHit,
    pub count: c_int,
    /// True when the search itself failed, as opposed to finding nothing.
    pub failed: bool,
}

/// # Safety
///
/// `path` must be null or a valid NUL-terminated string.
#[no_mangle]
pub unsafe extern "C" fn fc_init_index(path: *const c_char) -> bool {
    let Some(path_str) = to_string(path) else {
        eprintln!("[ffi] fc_init_index called with null path");
        return false;
    };

    match init_index(&path_str) {
        Ok(()) => true,
        Err(err) => {
            eprintln!("[ffi] init_index failed: {err}");
            false
        }
    }
}

#[no_mangle]
pub extern "C" fn fc_close_index() {
    close_index();
}

/// # Safety
///
/// `meta` must be null or point to a valid `FCFileMeta` whose strings are null or valid
/// NUL-terminated strings; `content` must be null or a valid NUL-terminated string.
#[no_mangle]
pub unsafe extern "C" fn fc_add_or_update(meta: *const FCFileMeta, content: *const c_char) -> bool {
    let Some(file_meta) = file_meta_from_ffi(meta) else {
        eprintln!("[ffi] fc_add_or_update received invalid meta");
        return false;
    };
    let content_opt = to_string(content);

    match add_or_update_file(file_meta, content_opt, false) {
        Ok(IndexUpdate::Added | IndexUpdate::Updated | IndexUpdate::Skipped) => true,
        Err(err) => {
            eprintln!("[ffi] add_or_update_file failed: {err}");
            false
        }
    }
}

/// Like `fc_add_or_update`, but rewrites the document even when its stored metadata matches.
/// Used to replace a name-only entry once the file's text can be read.
/// # Safety
///
/// Same as `fc_add_or_update`.
#[no_mangle]
pub unsafe extern "C" fn fc_add_or_update_forced(
    meta: *const FCFileMeta,
    content: *const c_char,
) -> bool {
    let Some(file_meta) = file_meta_from_ffi(meta) else {
        eprintln!("[ffi] fc_add_or_update_forced received invalid meta");
        return false;
    };
    match add_or_update_file(file_meta, to_string(content), true) {
        Ok(_) => true,
        Err(err) => {
            eprintln!("[ffi] forced add_or_update_file failed: {err}");
            false
        }
    }
}

/// Stages a name-only, text-pending document when the index has none for this file. Returns
/// false on error; otherwise sets `*added` (when non-null) to whether a document was staged.
/// # Safety
///
/// `meta` as for `fc_add_or_update`; `added` must be null or valid for one `bool` write.
#[no_mangle]
pub unsafe extern "C" fn fc_add_name_if_absent(meta: *const FCFileMeta, added: *mut bool) -> bool {
    let Some(file_meta) = file_meta_from_ffi(meta) else {
        eprintln!("[ffi] fc_add_name_if_absent received invalid meta");
        return false;
    };
    match crate::indexer::add_name_if_absent(file_meta) {
        Ok(staged) => {
            if !added.is_null() {
                unsafe { *added = staged };
            }
            true
        }
        Err(err) => {
            eprintln!("[ffi] add_name_if_absent failed: {err}");
            false
        }
    }
}

/// Discards every add and delete staged since the last commit.
#[no_mangle]
pub extern "C" fn fc_rollback() -> bool {
    match crate::indexer::rollback() {
        Ok(()) => true,
        Err(err) => {
            eprintln!("[ffi] rollback failed: {err}");
            false
        }
    }
}

/// # Safety
///
/// `meta` as for `fc_add_or_update`.
#[no_mangle]
pub unsafe extern "C" fn fc_should_reindex(meta: *const FCFileMeta) -> bool {
    let Some(file_meta) = file_meta_from_ffi(meta) else {
        eprintln!("[ffi] fc_should_reindex received invalid meta");
        return false;
    };

    match crate::should_reindex(&file_meta) {
        Ok(should) => should,
        Err(err) => {
            eprintln!("[ffi] should_reindex failed: {err}");
            true
        }
    }
}

#[no_mangle]
pub extern "C" fn fc_commit_and_refresh() -> bool {
    match commit() {
        Ok(()) => true,
        Err(err) => {
            eprintln!("[ffi] commit failed: {err}");
            false
        }
    }
}

/// # Safety
///
/// `query` must be null or point to a valid `FCQuery`: `q` and `glob` null or valid
/// NUL-terminated strings, and `roots` and `exts` valid for `roots_count` and `exts_count` such
/// strings when the count is positive.
#[no_mangle]
pub unsafe extern "C" fn fc_search(query: *const FCQuery) -> FCResults {
    let Some(query_ref) = (unsafe { query.as_ref() }) else {
        eprintln!("[ffi] fc_search received null query pointer");
        return FCResults {
            hits: ptr::null_mut(),
            count: 0,
            failed: true,
        };
    };

    let term = to_string(query_ref.q).unwrap_or_default();
    let glob = to_string(query_ref.glob);
    let scope = match query_ref.scope {
        0 => SearchDomain::Name,
        1 => SearchDomain::Content,
        2 => SearchDomain::Both,
        _ => SearchDomain::Both,
    };
    let limit = if query_ref.limit <= 0 {
        50
    } else {
        query_ref.limit as usize
    };

    let Some(roots) = strings_from_ffi(query_ref.roots, query_ref.roots_count) else {
        eprintln!("[ffi] fc_search received invalid roots");
        return FCResults {
            hits: ptr::null_mut(),
            count: 0,
            failed: true,
        };
    };

    let Some(extensions) = strings_from_ffi(query_ref.exts, query_ref.exts_count) else {
        eprintln!("[ffi] fc_search received invalid file types");
        return FCResults {
            hits: ptr::null_mut(),
            count: 0,
            failed: true,
        };
    };

    let sort = match query_ref.sort {
        0 => SearchSort::Relevance,
        1 => SearchSort::Modified,
        2 => SearchSort::Created,
        3 => SearchSort::Added,
        other => {
            eprintln!("[ffi] fc_search received unknown sort {other}");
            return FCResults {
                hits: ptr::null_mut(),
                count: 0,
                failed: true,
            };
        }
    };

    let ascending = match query_ref.ascending {
        0 => false,
        1 => true,
        other => {
            eprintln!("[ffi] fc_search received invalid direction {other}");
            return FCResults {
                hits: ptr::null_mut(),
                count: 0,
                failed: true,
            };
        }
    };

    let search_query = SearchQuery {
        term,
        search_in: scope,
        path_glob: glob,
        roots,
        extensions,
        limit,
        sort,
        ascending,
    };

    let hits = match search(search_query) {
        Ok(results) => results,
        Err(err) => {
            eprintln!("[ffi] search failed: {err}");
            return FCResults {
                hits: ptr::null_mut(),
                count: 0,
                failed: true,
            };
        }
    };

    if hits.is_empty() {
        return FCResults {
            hits: ptr::null_mut(),
            count: 0,
            failed: false,
        };
    }

    let mut ffi_hits = Vec::with_capacity(hits.len());

    for hit in hits {
        match (CString::new(hit.path), CString::new(hit.name)) {
            (Ok(path_cstr), Ok(name_cstr)) => {
                let path_ptr = path_cstr.into_raw();
                let name_ptr = name_cstr.into_raw();
                ffi_hits.push(FCHit {
                    path: path_ptr,
                    name: name_ptr,
                    mtime: hit.modified_at.unwrap_or(0),
                    size: hit.size.unwrap_or(0),
                    score: hit.score,
                    created: date_to_ffi(hit.created_at),
                    added: date_to_ffi(hit.added_at),
                });
            }
            _ => {
                eprintln!("[ffi] encountered string with interior NUL; skipping hit");
            }
        }
    }

    if ffi_hits.is_empty() {
        return FCResults {
            hits: ptr::null_mut(),
            count: 0,
            failed: false,
        };
    }

    let mut boxed = ffi_hits.into_boxed_slice();
    let count = boxed.len() as c_int;
    let ptr = boxed.as_mut_ptr();
    std::mem::forget(boxed);

    FCResults {
        hits: ptr,
        count,
        failed: false,
    }
}

#[repr(C)]
pub struct FCPathList {
    pub paths: *mut *mut c_char,
    pub count: c_int,
    pub failed: bool,
}

/// Paths of the indexed documents at or below `root`. Free with `fc_free_path_list`.
/// # Safety
///
/// `root` must be null or a valid NUL-terminated string.
#[no_mangle]
pub unsafe extern "C" fn fc_indexed_paths_under(root: *const c_char) -> FCPathList {
    let failed = FCPathList {
        paths: ptr::null_mut(),
        count: 0,
        failed: true,
    };
    let Some(root) = to_string(root) else {
        return failed;
    };
    let paths = match crate::indexer::indexed_paths_under(&root) {
        Ok(paths) => paths,
        Err(err) => {
            eprintln!("[ffi] indexed_paths_under failed: {err}");
            return failed;
        }
    };
    let raw: Vec<*mut c_char> = paths
        .into_iter()
        .filter_map(|p| CString::new(p).ok())
        .map(CString::into_raw)
        .collect();
    if raw.is_empty() {
        return FCPathList {
            paths: ptr::null_mut(),
            count: 0,
            failed: false,
        };
    }
    let Ok(count) = c_int::try_from(raw.len()) else {
        for pointer in raw {
            unsafe { drop(CString::from_raw(pointer)) };
        }
        return failed;
    };
    // Box::into_raw keeps the provenance that fc_free_path_list's Box::from_raw needs.
    let pointer = Box::into_raw(raw.into_boxed_slice()) as *mut *mut c_char;
    FCPathList {
        paths: pointer,
        count,
        failed: false,
    }
}

/// # Safety
///
/// `list` must be null or point to an `FCPathList` returned by `fc_indexed_paths_under`
/// and not yet freed.
#[no_mangle]
pub unsafe extern "C" fn fc_free_path_list(list: *mut FCPathList) {
    let Some(list) = (unsafe { list.as_mut() }) else {
        return;
    };
    if list.paths.is_null() || list.count <= 0 {
        list.paths = ptr::null_mut();
        list.count = 0;
        return;
    }
    let slice = ptr::slice_from_raw_parts_mut(list.paths, list.count as usize);
    list.paths = ptr::null_mut();
    list.count = 0;
    let boxed: Box<[*mut c_char]> = unsafe { Box::from_raw(slice) };
    for pointer in boxed.into_vec() {
        if !pointer.is_null() {
            unsafe { drop(CString::from_raw(pointer)) };
        }
    }
}

/// Removes the document for `path`; takes effect at the next commit.
/// # Safety
///
/// `path` must be null or a valid NUL-terminated string.
#[no_mangle]
pub unsafe extern "C" fn fc_remove_path(path: *const c_char) -> bool {
    let Some(path) = to_string(path) else {
        return false;
    };
    match crate::indexer::remove_path(&path) {
        Ok(()) => true,
        Err(err) => {
            eprintln!("[ffi] remove_path failed: {err}");
            false
        }
    }
}

/// # Safety
///
/// `results` must be null or point to an `FCResults` returned by `fc_search` and not yet freed.
#[no_mangle]
pub unsafe extern "C" fn fc_free_results(results: *mut FCResults) {
    if results.is_null() {
        return;
    }

    let results_ref = unsafe { &mut *results };

    // Guard against double-free by checking both conditions
    if results_ref.hits.is_null() || results_ref.count <= 0 {
        results_ref.hits = ptr::null_mut();
        results_ref.count = 0;
        return;
    }

    let count = results_ref.count as usize;
    let hits_ptr = results_ref.hits;

    // Immediately null out to prevent double-free
    results_ref.hits = ptr::null_mut();
    results_ref.count = 0;

    // Now safely free the memory
    let slice_ptr = ptr::slice_from_raw_parts_mut(hits_ptr, count);
    let boxed: Box<[FCHit]> = unsafe { Box::from_raw(slice_ptr) };

    for hit in boxed.into_vec() {
        if !hit.path.is_null() {
            unsafe {
                drop(CString::from_raw(hit.path));
            }
        }
        if !hit.name.is_null() {
            unsafe {
                drop(CString::from_raw(hit.name));
            }
        }
    }
}

fn to_string(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        None
    } else {
        unsafe { Some(CStr::from_ptr(ptr).to_string_lossy().into_owned()) }
    }
}

fn strings_from_ffi(strings: *const *const c_char, count: c_int) -> Option<Vec<String>> {
    if count == 0 {
        return Some(Vec::new());
    }
    if count < 0 || strings.is_null() {
        return None;
    }
    let pointers = unsafe { std::slice::from_raw_parts(strings, count as usize) };
    pointers.iter().map(|&p| to_string(p)).collect()
}

fn file_meta_from_ffi(meta: *const FCFileMeta) -> Option<FileMeta> {
    let meta_ref = unsafe { meta.as_ref() }?;

    let path = to_string(meta_ref.path)?;
    let name = to_string(meta_ref.name)?;
    let ext = to_string(meta_ref.ext).filter(|s| !s.is_empty());

    Some(FileMeta {
        path,
        name,
        ext,
        modified_at: meta_ref.mtime,
        size: meta_ref.size,
        inode: meta_ref.inode,
        dev: meta_ref.dev,
        change_token: meta_ref.change_token,
        created_at: date_from_ffi(meta_ref.created),
        added_at: date_from_ffi(meta_ref.added),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::TEST_MUTEX;
    use std::ffi::CString;
    use std::fs;
    use tempfile::tempdir;

    #[test]
    fn ffi_roundtrip_search() {
        // SAFETY: every pointer passed below comes from a live CString or struct in this test.
        unsafe {
            let _guard = TEST_MUTEX.lock().unwrap();

            let dir = tempdir().unwrap();
            let index_dir = CString::new(dir.path().to_str().unwrap()).unwrap();
            assert!(fc_init_index(index_dir.as_ptr()));

            let file_path = dir.path().join("hello.txt");
            fs::write(&file_path, "hello world").unwrap();

            let path_c = CString::new(file_path.to_str().unwrap()).unwrap();
            let name_c = CString::new("hello.txt").unwrap();
            let ext_c = CString::new("txt").unwrap();
            let content_c = CString::new("hello world").unwrap();

            let meta = FCFileMeta {
                path: path_c.as_ptr(),
                name: name_c.as_ptr(),
                ext: ext_c.as_ptr(),
                mtime: 0,
                size: 11,
                inode: 0,
                dev: 0,
                change_token: 0,
                created: FC_DATE_UNKNOWN,
                added: FC_DATE_UNKNOWN,
            };

            assert!(fc_add_or_update(&meta, content_c.as_ptr()));
            assert!(fc_commit_and_refresh());

            let query_c = CString::new("hello").unwrap();
            let query = FCQuery {
                q: query_c.as_ptr(),
                glob: std::ptr::null(),
                scope: 2,
                limit: 10,
                roots: std::ptr::null(),
                roots_count: 0,
                sort: 0,
                ascending: 0,
                exts: std::ptr::null(),
                exts_count: 0,
            };

            let mut results = fc_search(&query as *const _);
            assert!(results.count > 0);

            let hits = std::slice::from_raw_parts(results.hits, results.count as usize);
            let first = &hits[0];
            let hit_path = CStr::from_ptr(first.path).to_str().unwrap();
            let hit_name = CStr::from_ptr(first.name).to_str().unwrap();
            assert_eq!(hit_path, file_path.to_str().unwrap());
            assert_eq!(hit_name, "hello.txt");

            fc_free_results(&mut results as *mut _);
            fc_close_index();
        }
    }

    #[test]
    fn ffi_pending_names_and_rollback() {
        // SAFETY: every pointer passed below comes from a live CString or struct in this test.
        unsafe {
            let _guard = TEST_MUTEX.lock().unwrap();

            // No index open: nothing to roll back, so it succeeds; a name cannot be written.
            fc_close_index();
            assert!(fc_rollback());

            let dir = tempdir().unwrap();
            let index_dir = CString::new(dir.path().to_str().unwrap()).unwrap();
            assert!(fc_init_index(index_dir.as_ptr()));

            let path_c = CString::new("/W/notes.txt").unwrap();
            let name_c = CString::new("notes.txt").unwrap();
            let meta = FCFileMeta {
                path: path_c.as_ptr(),
                name: name_c.as_ptr(),
                ext: std::ptr::null(),
                mtime: 5,
                size: 1,
                inode: 0,
                dev: 0,
                change_token: 9,
                created: FC_DATE_UNKNOWN,
                added: FC_DATE_UNKNOWN,
            };

            let mut added = false;
            assert!(fc_add_name_if_absent(&meta, &mut added));
            assert!(added);
            assert!(fc_rollback());
            assert!(fc_commit_and_refresh());
            assert!(
                fc_should_reindex(&meta),
                "the rolled-back name was never committed"
            );

            // The rolled-back name is gone, so the same name is staged again.
            added = false;
            assert!(fc_add_name_if_absent(&meta, &mut added));
            assert!(added, "rollback discarded the staged name");
            assert!(fc_commit_and_refresh());
            assert!(fc_add_name_if_absent(&meta, std::ptr::null_mut()));
            assert!(fc_add_name_if_absent(&meta, &mut added));
            assert!(!added, "a committed document is present");
            assert!(fc_should_reindex(&meta), "a pending name always reindexes");

            fc_close_index();
        }
    }

    #[test]
    fn ffi_reports_failed_searches_and_forced_updates() {
        // SAFETY: every pointer passed below comes from a live CString or struct in this test.
        unsafe {
            let _guard = TEST_MUTEX.lock().unwrap();

            // No index: the search fails, which is different from finding nothing.
            fc_close_index();
            let query_c = CString::new("anything").unwrap();
            let mut query = FCQuery {
                q: query_c.as_ptr(),
                glob: std::ptr::null(),
                scope: 2,
                limit: 10,
                roots: std::ptr::null(),
                roots_count: 0,
                sort: 0,
                ascending: 0,
                exts: std::ptr::null(),
                exts_count: 0,
            };
            let mut failed = fc_search(&query as *const _);
            assert!(failed.failed);
            fc_free_results(&mut failed as *mut _);

            let dir = tempdir().unwrap();
            let index_dir = CString::new(dir.path().to_str().unwrap()).unwrap();
            assert!(fc_init_index(index_dir.as_ptr()));

            let path_c = CString::new("/Work/report.pdf").unwrap();
            let name_c = CString::new("report.pdf").unwrap();
            let ext_c = CString::new("pdf").unwrap();
            let meta = FCFileMeta {
                path: path_c.as_ptr(),
                name: name_c.as_ptr(),
                ext: ext_c.as_ptr(),
                mtime: 5,
                size: 10,
                inode: 0,
                dev: 0,
                change_token: 0,
                created: FC_DATE_UNKNOWN,
                added: FC_DATE_UNKNOWN,
            };
            // Name only first, as when the text could not be read yet.
            assert!(fc_add_or_update(&meta, std::ptr::null()));
            assert!(fc_commit_and_refresh());

            let body_c = CString::new("synthetic hypertension memo").unwrap();
            let term_c = CString::new("hypertension").unwrap();
            query.q = term_c.as_ptr();

            // Unchanged metadata: an ordinary update is skipped, so the text is still missing.
            assert!(fc_add_or_update(&meta, body_c.as_ptr()));
            assert!(fc_commit_and_refresh());
            let mut none = fc_search(&query as *const _);
            assert!(!none.failed);
            assert_eq!(none.count, 0);
            fc_free_results(&mut none as *mut _);

            // A forced update replaces the name-only entry.
            assert!(fc_add_or_update_forced(&meta, body_c.as_ptr()));
            assert!(fc_commit_and_refresh());
            let root_c = CString::new("/Work").unwrap();
            let other_c = CString::new("/Elsewhere").unwrap();
            let roots = [root_c.as_ptr()];
            query.roots = roots.as_ptr();
            query.roots_count = 1;
            let mut found = fc_search(&query as *const _);
            assert!(!found.failed);
            assert_eq!(found.count, 1);
            fc_free_results(&mut found as *mut _);

            // The forced write replaced the name-only entry instead of adding a second document.
            let name_c = CString::new("report").unwrap();
            query.q = name_c.as_ptr();
            query.scope = 0;
            let mut by_name = fc_search(&query as *const _);
            assert!(!by_name.failed);
            assert_eq!(by_name.count, 1);
            fc_free_results(&mut by_name as *mut _);
            query.q = term_c.as_ptr();
            query.scope = 2;

            let other = [other_c.as_ptr()];
            query.roots = other.as_ptr();
            let mut filtered = fc_search(&query as *const _);
            assert!(!filtered.failed);
            assert_eq!(filtered.count, 0);
            fc_free_results(&mut filtered as *mut _);

            // A root count without a root array, or a negative count, is a caller error.
            query.roots = std::ptr::null();
            let mut invalid = fc_search(&query as *const _);
            assert!(invalid.failed);
            fc_free_results(&mut invalid as *mut _);
            query.roots_count = -1;
            let mut negative = fc_search(&query as *const _);
            assert!(negative.failed);
            fc_free_results(&mut negative as *mut _);

            // File types follow the same rules, and stand alone without words.
            query.roots_count = 0;
            let empty_c = CString::new("").unwrap();
            let pdf_c = CString::new("pdf").unwrap();
            let txt_c = CString::new("txt").unwrap();
            query.q = empty_c.as_ptr();
            for (kind, expected) in [(&pdf_c, 1), (&txt_c, 0)] {
                let kinds = [kind.as_ptr()];
                query.exts = kinds.as_ptr();
                query.exts_count = 1;
                let mut of_type = fc_search(&query as *const _);
                assert!(!of_type.failed);
                assert_eq!(of_type.count, expected);
                fc_free_results(&mut of_type as *mut _);
            }
            query.exts = std::ptr::null();
            for bad in [1, -1] {
                query.exts_count = bad;
                let mut failed = fc_search(&query as *const _);
                assert!(failed.failed, "file type count {bad}");
                fc_free_results(&mut failed as *mut _);
            }

            fc_close_index();
        }
    }

    #[test]
    fn ffi_carries_dates_and_rejects_unknown_sorts() {
        // SAFETY: every pointer passed below comes from a live CString or struct in this test.
        unsafe {
            let _guard = TEST_MUTEX.lock().unwrap();
            assert_eq!(fc_abi_version(), FC_ABI_VERSION);

            let dir = tempdir().unwrap();
            let index_dir = CString::new(dir.path().to_str().unwrap()).unwrap();
            assert!(fc_init_index(index_dir.as_ptr()));

            let ext_c = CString::new("txt").unwrap();
            let body_c = CString::new("ledger").unwrap();
            let entries = [
                ("/W/a.txt", "a.txt", 300, -86_400, FC_DATE_UNKNOWN),
                ("/W/b.txt", "b.txt", 100, 500, 400),
            ];
            let owned: Vec<(CString, CString)> = entries
                .iter()
                .map(|(p, n, ..)| (CString::new(*p).unwrap(), CString::new(*n).unwrap()))
                .collect();
            for ((path_c, name_c), (_, _, mtime, created, added)) in
                owned.iter().zip(entries.iter())
            {
                let meta = FCFileMeta {
                    path: path_c.as_ptr(),
                    name: name_c.as_ptr(),
                    ext: ext_c.as_ptr(),
                    mtime: *mtime,
                    size: 1,
                    inode: 0,
                    dev: 0,
                    change_token: 0,
                    created: *created,
                    added: *added,
                };
                assert!(fc_add_or_update(&meta, body_c.as_ptr()));
            }
            assert!(fc_commit_and_refresh());

            let mut query = FCQuery {
                q: body_c.as_ptr(),
                glob: std::ptr::null(),
                scope: 2,
                limit: 10,
                roots: std::ptr::null(),
                roots_count: 0,
                sort: 2,
                ascending: 0,
                exts: std::ptr::null(),
                exts_count: 0,
            };
            let mut by_created = fc_search(&query as *const _);
            assert!(!by_created.failed);
            let hits = std::slice::from_raw_parts(by_created.hits, by_created.count as usize);
            let first = CStr::from_ptr(hits[0].path).to_str().unwrap();
            assert_eq!(first, "/W/b.txt");
            assert_eq!((hits[0].created, hits[0].added), (500, 400));
            assert_eq!((hits[1].created, hits[1].added), (-86_400, FC_DATE_UNKNOWN));
            fc_free_results(&mut by_created as *mut _);

            query.ascending = 1;
            let mut oldest = fc_search(&query as *const _);
            assert!(!oldest.failed);
            let hits = std::slice::from_raw_parts(oldest.hits, oldest.count as usize);
            assert_eq!(CStr::from_ptr(hits[0].path).to_str().unwrap(), "/W/a.txt");
            fc_free_results(&mut oldest as *mut _);

            for bad in [-1, 2] {
                query.ascending = bad;
                let mut failed = fc_search(&query as *const _);
                assert!(failed.failed, "direction {bad}");
                fc_free_results(&mut failed as *mut _);
            }
            query.ascending = 0;
            for bad in [-1, 4, 99] {
                query.sort = bad;
                let mut failed = fc_search(&query as *const _);
                assert!(failed.failed, "sort {bad}");
                fc_free_results(&mut failed as *mut _);
            }
            fc_close_index();
        }
    }
}
