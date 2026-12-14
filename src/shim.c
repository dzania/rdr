#include "shim.h"

#include <math.h>
#include <md4c-html.h>
#include <mupdf/fitz.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>

struct doc {
    // The shared context: see context().
    fz_context *ctx;
    fz_document *document;
    int page_count;
    // Set by the first doc_outline call that loads the outline or finds it
    // unreadable, to DOC_OK or DOC_E_OUTLINE. Later calls return it without
    // parsing again. The items' titles point into the outline tree, so both
    // live until doc_close.
    int outline_loaded;
    int outline_status;
    fz_outline *outline;
    doc_outline_item *outline_items;
    int outline_count;
    // The structured text of page text_page, or NULL. One page is enough:
    // a selection never spans pages.
    fz_stext_page *text;
    int text_page;
};

// rdr owns the terminal while it runs, and MuPDF's default handlers would
// print warnings over the alternate screen.
static void discard(void *user, const char *message) {
    (void)user;
    (void)message;
}

static void set_message(char *message, size_t message_len, const char *text) {
    if (message_len > 0) snprintf(message, message_len, "%s", text);
}

// Markdown is laid out on A4 pages, so at fit width it reads like a
// printed page, and a bookmark's position in points stays put.
#define MARKDOWN_PAGE_WIDTH 595
#define MARKDOWN_PAGE_HEIGHT 842
#define MARKDOWN_FONT_SIZE 11
// Larger files are refused: MuPDF lays out the whole document on open,
// about 2.5 ms per 10 KB of HTML, so this already takes seconds.
#define MARKDOWN_BYTES_MAX (16 << 20)

// A GitHub-like look, in the CSS subset MuPDF lays out.
static const char markdown_head[] =
    "<!DOCTYPE html><html><head><meta charset=\"utf-8\"><style>"
    "@page{margin:42pt 48pt}"
    "body{font-family:sans-serif;line-height:1.45}"
    "h1,h2,h3,h4,h5,h6{margin:1.1em 0 .5em;line-height:1.25}"
    "h1,h2{padding-bottom:.2em;border-bottom:1px solid #d0d7de}"
    "h1{font-size:1.9em}h2{font-size:1.45em}h3{font-size:1.2em}h4,h5,h6{font-size:1em}"
    "p,ul,ol,pre,blockquote,table{margin:0 0 .8em}"
    "code{font-family:monospace;font-size:.9em;background-color:#eff1f3}"
    "pre{padding:.7em;background-color:#f6f8fa;white-space:pre-wrap}"
    "pre code{font-size:.85em;background-color:transparent}"
    "blockquote{margin-left:0;padding-left:.9em;border-left:3pt solid #d0d7de;color:#59636e}"
    "th,td{padding:.25em .6em;border:1px solid #d0d7de}"
    "th{font-weight:bold;background-color:#f6f8fa}"
    "hr{border:0;border-top:1px solid #d0d7de}"
    "a{color:#0969da;text-decoration:none}"
    "img{max-width:100%}"
    "</style></head><body>";
static const char markdown_tail[] = "</body></html>";

// HTML from md4c, grown with realloc. md4c's callback cannot throw, so a
// failed allocation is only recorded and reported once md4c returns.
typedef struct html_sink {
    char *data;
    size_t len;
    size_t cap;
    int failed;
} html_sink;

static void sink_append(const MD_CHAR *text, MD_SIZE size, void *user) {
    html_sink *sink = user;
    if (sink->failed) return;
    if (size > sink->cap - sink->len) {
        size_t cap = sink->cap ? sink->cap : 4096;
        while (cap - sink->len < size) {
            if (cap > SIZE_MAX / 2) {
                sink->failed = 1;
                return;
            }
            cap *= 2;
        }
        char *data = realloc(sink->data, cap);
        if (!data) {
            sink->failed = 1;
            return;
        }
        sink->data = data;
        sink->cap = cap;
    }
    memcpy(sink->data + sink->len, text, size);
    sink->len += size;
}

static int has_suffix(const char *path, const char *suffix) {
    size_t len = strlen(path);
    size_t suffix_len = strlen(suffix);
    return len > suffix_len && strcasecmp(path + len - suffix_len, suffix) == 0;
}

// MuPDF opens no Markdown itself, so it is known by its extension.
static int is_markdown(const char *path) {
    static const char *const suffixes[] = {".md", ".markdown", ".mdown", ".mkd", ".mkdn"};
    for (size_t i = 0; i < sizeof suffixes / sizeof suffixes[0]; i++) {
        if (has_suffix(path, suffixes[i])) return 1;
    }
    return 0;
}

// Converts the Markdown at path to HTML and lets MuPDF lay it out, with
// path's directory as the base for relative images. Can throw.
static fz_document *open_markdown(fz_context *ctx, const char *path) {
    html_sink html = {0};
    fz_buffer *volatile markdown = NULL;
    fz_buffer *volatile page = NULL;
    fz_stream *volatile stream = NULL;
    fz_archive *volatile dir = NULL;
    char *volatile dir_path = NULL;
    fz_document *volatile document = NULL;
    fz_try(ctx) {
        markdown = fz_read_file(ctx, path);
        unsigned char *bytes = NULL;
        size_t len = fz_buffer_storage(ctx, markdown, &bytes);
        if (len > MARKDOWN_BYTES_MAX) fz_throw(ctx, FZ_ERROR_LIMIT, "Markdown file larger than 16 MiB");
        sink_append(markdown_head, sizeof markdown_head - 1, &html);
        int flags = MD_DIALECT_GITHUB;
        if (md_html((const MD_CHAR *)bytes, (MD_SIZE)len, sink_append, &html, flags, MD_HTML_FLAG_SKIP_UTF8_BOM) != 0) {
            fz_throw(ctx, FZ_ERROR_FORMAT, "cannot convert the Markdown");
        }
        sink_append(markdown_tail, sizeof markdown_tail - 1, &html);
        if (html.failed) fz_throw(ctx, FZ_ERROR_SYSTEM, "out of memory");

        page = fz_new_buffer_from_copied_data(ctx, (const unsigned char *)html.data, html.len);
        stream = fz_open_buffer(ctx, page);
        dir_path = fz_strdup(ctx, path);
        char *slash = strrchr(dir_path, '/');
        if (slash == dir_path) slash[1] = 0; // A file in the root directory.
        else if (slash) *slash = 0;
        else strcpy(dir_path, ".");
        dir = fz_open_directory(ctx, dir_path);
        document = fz_open_document_with_stream_and_dir(ctx, "text/html", stream, dir);
        fz_layout_document(ctx, document, MARKDOWN_PAGE_WIDTH, MARKDOWN_PAGE_HEIGHT, MARKDOWN_FONT_SIZE);
    }
    fz_always(ctx) {
        free(html.data);
        fz_free(ctx, dir_path);
        fz_drop_archive(ctx, dir);
        fz_drop_stream(ctx, stream);
        fz_drop_buffer(ctx, page);
        fz_drop_buffer(ctx, markdown);
    }
    fz_catch(ctx) {
        fz_drop_document(ctx, document);
        fz_rethrow(ctx);
    }
    return document;
}

// PDFs up to this size are read into memory on open; see open_file.
#define PDF_IN_MEMORY_BYTES_MAX (64 << 20)

// Opens path, reading a PDF into memory first. pdflatex rewrites its PDF
// in place, and MuPDF reads a document opened by path as pages need it:
// a page shown during a compile would then be read from a half-written
// file. Can throw.
static fz_document *open_file(fz_context *ctx, const char *path) {
    struct stat st;
    int in_memory = has_suffix(path, ".pdf") && stat(path, &st) == 0 && S_ISREG(st.st_mode) &&
                    st.st_size <= PDF_IN_MEMORY_BYTES_MAX;
    if (!in_memory) return fz_open_document(ctx, path);
    fz_buffer *volatile bytes = NULL;
    fz_document *document = NULL;
    fz_try(ctx) {
        bytes = fz_read_file(ctx, path);
        // Keeps its own reference to the buffer.
        document = fz_open_document_with_buffer(ctx, "application/pdf", bytes);
    }
    fz_always(ctx) {
        fz_drop_buffer(ctx, bytes);
    }
    fz_catch(ctx) {
        fz_rethrow(ctx);
    }
    return document;
}

// One context for every document, made on first use and kept for the
// process. A reload then opens the new version with MuPDF's fonts and
// caches warm, which halves the time to lay out Markdown and removes
// spikes of 200 ms. Not thread-safe: rdr opens and renders on one thread.
static fz_context *shared_context;

static fz_context *context(void) {
    if (shared_context) return shared_context;
    fz_context *ctx = fz_new_context(NULL, NULL, FZ_STORE_DEFAULT);
    if (!ctx) return NULL;
    fz_set_error_callback(ctx, discard, NULL);
    fz_set_warning_callback(ctx, discard, NULL);
    volatile int registered = 0;
    fz_try(ctx) {
        fz_register_document_handlers(ctx);
        registered = 1;
    }
    fz_catch(ctx) {
        fz_ignore_error(ctx);
    }
    if (!registered) {
        fz_drop_context(ctx);
        return NULL;
    }
    shared_context = ctx;
    return ctx;
}

static void drop(fz_context *ctx, fz_document *document) {
    fz_drop_document(ctx, document);
}

int doc_open(const char *path, doc **out, int *page_count_out, char *message, size_t message_len) {
    *out = NULL;
    *page_count_out = 0;
    set_message(message, message_len, "");

    fz_context *ctx = context();
    if (!ctx) {
        set_message(message, message_len, "cannot create MuPDF context");
        return DOC_E_NOMEM;
    }

    // Volatile: written inside fz_try and read after a possible longjmp.
    fz_document *volatile document = NULL;
    volatile int page_count = 0;
    fz_try(ctx) {
        document = is_markdown(path) ? open_markdown(ctx, path) : open_file(ctx, path);
        page_count = fz_count_pages(ctx, document);
    }
    fz_catch(ctx) {
        set_message(message, message_len, fz_caught_message(ctx));
        fz_ignore_error(ctx);
        drop(ctx, document);
        return DOC_E_OPEN;
    }
    if (page_count < 1) {
        set_message(message, message_len, "document has no pages");
        drop(ctx, document);
        return DOC_E_OPEN;
    }

    doc *d = malloc(sizeof *d);
    if (!d) {
        set_message(message, message_len, "out of memory");
        drop(ctx, document);
        return DOC_E_NOMEM;
    }
    *d = (doc){.ctx = ctx, .document = document, .page_count = page_count};
    *out = d;
    *page_count_out = page_count;
    return DOC_OK;
}

void doc_close(doc *d) {
    fz_drop_stext_page(d->ctx, d->text);
    free(d->outline_items);
    fz_drop_outline(d->ctx, d->outline);
    drop(d->ctx, d->document);
    free(d);
}

// The page's bounds, scaled and rounded to whole pixels as
// fz_new_pixmap_from_page rounds them.
static fz_irect pixel_box(fz_rect bounds, float scale) {
    return fz_round_rect(fz_transform_rect(bounds, fz_scale(scale, scale)));
}

int doc_page_bounds(doc *d, int page, doc_rect *out) {
    fz_context *ctx = d->ctx;
    fz_page *volatile loaded = NULL;
    fz_rect bounds = fz_empty_rect;
    fz_try(ctx) {
        loaded = fz_load_page(ctx, d->document, page);
        bounds = fz_bound_page(ctx, loaded);
    }
    fz_always(ctx) {
        fz_drop_page(ctx, loaded);
    }
    fz_catch(ctx) {
        fz_ignore_error(ctx);
        return DOC_E_PAGE;
    }

    // !(w > 0) also catches NaN; infinite corners make x0 or w infinite.
    float w = bounds.x1 - bounds.x0;
    float h = bounds.y1 - bounds.y0;
    if (!(w > 0) || !(h > 0)) return DOC_E_PAGE;
    if (!isfinite(bounds.x0) || !isfinite(bounds.y0) || !isfinite(w) || !isfinite(h)) return DOC_E_PAGE;
    *out = (doc_rect){.x0 = bounds.x0, .y0 = bounds.y0, .x1 = bounds.x1, .y1 = bounds.y1};
    return DOC_OK;
}

// The page an entry points to, or -1. Can throw: resolving a link may load
// part of the document.
static int outline_page(fz_context *ctx, doc *d, const fz_outline *node, float *y) {
    fz_location location = node->page;
    float x = 0;
    *y = node->y;
    if (location.page < 0 && node->uri && !fz_is_external_link(ctx, node->uri)) {
        location = fz_resolve_link(ctx, d->document, node->uri, &x, y);
    }
    if (location.page < 0) return -1;
    int page = fz_page_number_from_location(ctx, d->document, location);
    return page >= 0 && page < d->page_count ? page : -1;
}

// Walks the tree in pre-order with an explicit stack, so a deep outline
// cannot overflow the C stack. Counts the entries, and fills items too when
// it is not NULL. Can throw only when filling.
static int walk_outline(fz_context *ctx, doc *d, fz_outline *root, doc_outline_item *items) {
    // pending[i] is the next sibling of the open ancestor at depth i.
    fz_outline *pending[DOC_OUTLINE_DEPTH_MAX];
    int depth = 0;
    int count = 0;
    fz_outline *node = root;
    while (node && count < DOC_OUTLINE_ITEMS_MAX) {
        if (items) {
            float y = 0;
            int page = outline_page(ctx, d, node, &y);
            items[count] = (doc_outline_item){
                .title = node->title ? node->title : "",
                .page = page,
                // NaN, infinite and negative positions all mean the top.
                .y = page >= 0 && isfinite(y) && y > 0 ? y : 0,
                .depth = depth,
                .open = node->is_open,
            };
        }
        count++;
        if (node->down && depth + 1 < DOC_OUTLINE_DEPTH_MAX) {
            pending[depth] = node->next;
            depth++;
            node = node->down;
        } else {
            node = node->next;
        }
        while (!node && depth > 0) {
            depth--;
            node = pending[depth];
        }
    }
    return count;
}

static int load_outline(doc *d) {
    fz_context *ctx = d->ctx;
    fz_outline *volatile outline = NULL;
    fz_try(ctx) {
        outline = fz_load_outline(ctx, d->document);
    }
    fz_catch(ctx) {
        fz_ignore_error(ctx);
        return DOC_E_OUTLINE;
    }

    int count = walk_outline(ctx, d, outline, NULL);
    doc_outline_item *items = NULL;
    if (count > 0) {
        items = calloc((size_t)count, sizeof *items);
        if (!items) {
            fz_drop_outline(ctx, outline);
            return DOC_E_NOMEM;
        }
        volatile int filled = 0;
        fz_try(ctx) {
            filled = walk_outline(ctx, d, outline, items);
        }
        fz_catch(ctx) {
            fz_ignore_error(ctx);
            free(items);
            fz_drop_outline(ctx, outline);
            return DOC_E_OUTLINE;
        }
        // Both walks see the same tree and stop at the same cap.
        if (filled != count) {
            free(items);
            fz_drop_outline(ctx, outline);
            return DOC_E_OUTLINE;
        }
    }
    d->outline = outline;
    d->outline_items = items;
    d->outline_count = count;
    return DOC_OK;
}

int doc_outline(doc *d, doc_outline_item **items, int *count) {
    if (!d->outline_loaded) {
        int status = load_outline(d);
        // Running out of memory may pass, so only that is retried. A broken
        // outline stays broken, and parsing it again on every call would
        // stall the viewer each time.
        if (status == DOC_E_NOMEM) return status;
        d->outline_loaded = 1;
        d->outline_status = status;
    }
    if (d->outline_status != DOC_OK) return d->outline_status;
    *items = d->outline_items;
    *count = d->outline_count;
    return DOC_OK;
}

int doc_image_size(doc_rect bounds, float scale, int *w, int *h) {
    fz_irect box = pixel_box(fz_make_rect(bounds.x0, bounds.y0, bounds.x1, bounds.y1), scale);
    int width = box.x1 - box.x0;
    int height = box.y1 - box.y0;
    if (width < 1 || height < 1) return DOC_E_PAGE;
    *w = width;
    *h = height;
    return DOC_OK;
}

int doc_render(doc *d, int page, float scale, unsigned char *samples, int w, int h) {
    fz_context *ctx = d->ctx;
    fz_page *volatile loaded = NULL;
    fz_pixmap *volatile pixmap = NULL;
    fz_device *volatile device = NULL;
    fz_try(ctx) {
        loaded = fz_load_page(ctx, d->document, page);
        // The same box fz_new_pixmap_from_page draws into, but over the
        // caller's samples, and as big as the caller made them.
        fz_matrix ctm = fz_scale(scale, scale);
        fz_irect box = pixel_box(fz_bound_page(ctx, loaded), scale);
        box.x1 = box.x0 + w;
        box.y1 = box.y0 + h;
        pixmap = fz_new_pixmap_with_bbox_and_data(ctx, fz_device_rgb(ctx), box, NULL, 0, samples);
        fz_clear_pixmap_with_value(ctx, pixmap, 0xff);
        device = fz_new_draw_device(ctx, ctm, pixmap);
        fz_run_page(ctx, loaded, device, fz_identity, NULL);
        fz_close_device(ctx, device);
    }
    fz_always(ctx) {
        fz_drop_device(ctx, device);
        // Leaves samples alone: the pixmap does not own them.
        fz_drop_pixmap(ctx, pixmap);
        fz_drop_page(ctx, loaded);
    }
    fz_catch(ctx) {
        fz_ignore_error(ctx);
        return DOC_E_RENDER;
    }
    return DOC_OK;
}

// Makes d->text the structured text of page. The old page's text is dropped
// first, so a failure leaves no text loaded rather than the wrong page's.
static int load_text(doc *d, int page) {
    if (d->text && d->text_page == page) return DOC_OK;
    fz_context *ctx = d->ctx;
    fz_drop_stext_page(ctx, d->text);
    d->text = NULL;

    fz_page *volatile loaded = NULL;
    fz_stext_page *volatile text = NULL;
    // Default flags: ligatures are split and whitespace becomes spaces,
    // which is what a pasted selection should contain.
    fz_stext_options options = {0};
    fz_try(ctx) {
        loaded = fz_load_page(ctx, d->document, page);
        text = fz_new_stext_page_from_page(ctx, loaded, &options);
    }
    fz_always(ctx) {
        fz_drop_page(ctx, loaded);
    }
    fz_catch(ctx) {
        fz_ignore_error(ctx);
        return DOC_E_TEXT;
    }
    d->text = text;
    d->text_page = page;
    return DOC_OK;
}

// Structured text uses the page's own coordinates, whose origin is the
// mediabox corner rather than (0, 0).
static fz_point to_text(const doc *d, doc_point p) {
    return fz_make_point(d->text->mediabox.x0 + p.x, d->text->mediabox.y0 + p.y);
}

int doc_highlight(doc *d, int page, doc_point a, doc_point b, doc_rect *rects, int rects_max, int *count) {
    *count = 0;
    int status = load_text(d, page);
    if (status != DOC_OK) return status;

    // Bounded by the caller's array, so this stays on the stack. MuPDF
    // writes at most rects_max quads.
    enum { QUADS_MAX = 1024 };
    fz_quad quads[QUADS_MAX];
    int quads_max = rects_max < QUADS_MAX ? rects_max : QUADS_MAX;
    // fz_highlight_selection walks the text without allocating, so it
    // cannot throw.
    int found = fz_highlight_selection(d->ctx, d->text, to_text(d, a), to_text(d, b), quads, quads_max);

    float x0 = d->text->mediabox.x0;
    float y0 = d->text->mediabox.y0;
    int written = 0;
    for (int i = 0; i < found && i < quads_max; i++) {
        fz_rect r = fz_rect_from_quad(quads[i]);
        // A degenerate font matrix can yield NaN or infinite corners.
        if (!isfinite(r.x0) || !isfinite(r.y0) || !isfinite(r.x1) || !isfinite(r.y1)) continue;
        if (!(r.x0 <= r.x1) || !(r.y0 <= r.y1)) continue;
        rects[written++] = (doc_rect){.x0 = r.x0 - x0, .y0 = r.y0 - y0, .x1 = r.x1 - x0, .y1 = r.y1 - y0};
    }
    *count = written;
    return DOC_OK;
}

int doc_copy(doc *d, int page, doc_point a, doc_point b, char **text) {
    *text = NULL;
    int status = load_text(d, page);
    if (status != DOC_OK) return status;

    fz_context *ctx = d->ctx;
    char *volatile copied = NULL;
    fz_try(ctx) {
        copied = fz_copy_selection(ctx, d->text, to_text(d, a), to_text(d, b), 0);
    }
    fz_catch(ctx) {
        fz_ignore_error(ctx);
        return DOC_E_TEXT;
    }
    if (!copied) return DOC_E_TEXT;
    *text = copied;
    return DOC_OK;
}

void doc_text_drop(doc *d, char *text) {
    fz_free(d->ctx, text);
}
