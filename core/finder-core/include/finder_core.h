#ifndef FINDER_CORE_H
#define FINDER_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    const char *path;
    const char *name;
    const char *ext;
    int64_t mtime;
    uint64_t size;
    uint64_t inode;
    uint64_t dev;
    /* Opaque file-version token (0 when unknown); compared on reindex, not part of the identity. */
    uint64_t change_token;
} FCFileMeta;

typedef struct {
    const char *q;
    const char *glob;
    int32_t scope;
    int32_t limit;
    /* Folders to search within. roots_count == 0 means no folder filter (roots is then ignored);
       a positive roots_count needs a non-NULL array of that many absolute paths; anything else
       (including a negative count) fails the search. */
    const char *const *roots;
    int32_t roots_count;
} FCQuery;

typedef struct {
    char *path;
    char *name;
    int64_t mtime;
    uint64_t size;
    float score;
} FCHit;

typedef struct {
    char **paths;
    int32_t count;
    bool failed;
} FCPathList;

typedef struct {
    FCHit *hits;
    int32_t count;
    /* True when the search failed, as opposed to finding nothing. */
    bool failed;
} FCResults;

bool fc_init_index(const char *index_dir);
void fc_close_index(void);
bool fc_should_reindex(const FCFileMeta *meta);
bool fc_add_or_update(const FCFileMeta *meta, const char *utf8_content_or_null);
/* Rewrites the document even when its stored metadata matches. */
bool fc_add_or_update_forced(const FCFileMeta *meta, const char *utf8_content_or_null);
bool fc_commit_and_refresh(void);
FCResults fc_search(const FCQuery *query);
void fc_free_results(FCResults *results);
/* Paths of indexed documents at or below an absolute root; free with fc_free_path_list. */
FCPathList fc_indexed_paths_under(const char *root);
void fc_free_path_list(FCPathList *list);
/* Removes every document whose stored path is exactly this path; takes effect at the next commit. */
bool fc_remove_path(const char *path);

#ifdef __cplusplus
}
#endif

#endif /* FINDER_CORE_H */
