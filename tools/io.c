// Host services for Blood. JSON values live until the next input line.
#define _POSIX_C_SOURCE 200809L
#include <jansson.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct { unsigned char *p; size_t n, cap; } Buffer;
typedef struct { char *key; size_t ordinal, n; unsigned char *data; } Row;
static Buffer buf;
static Row *rows;
static size_t line, count, capacity;
static json_t *doc;
static void fail(const char *s) {
    fprintf(stderr,"kaikki line %zu: %s\n",line,s);
    exit(1);
}
static void *resize(void *p,size_t n) {
    p=realloc(p,n);
    if (!p) fail("out of memory");
    return p;
}
uintptr_t next_json(void) {
    static char *s;
    static size_t cap;
    json_decref(doc);
    ssize_t n=getline(&s,&cap,stdin);
    if (n<0) {
        if (!feof(stdin) || ferror(stdin)) fail("input failure");
        free(s);
        return 0;
    }
    ++line;
    if (n>64*1024*1024 || memchr(s,0,n)) fail("invalid line");
    json_error_t err;
    doc=json_loadb(s,n,JSON_REJECT_DUPLICATES,&err);
    if (!doc) fail(err.text);
    if (!json_is_object(doc)) fail("expected JSON object");
    return (uintptr_t)doc;
}
uintptr_t field(uintptr_t obj,const char *key) {
    if (!json_is_object((json_t *)obj)) fail("expected object");
    return (uintptr_t)json_object_get((void *)obj,key);
}
int32_t items(uintptr_t arr) {
    if (!arr) return 0;
    if (!json_is_array((json_t *)arr)) fail("expected array");
    return (int32_t)json_array_size((void *)arr);
}
uintptr_t item(uintptr_t arr,int32_t i) {
    return (uintptr_t)json_array_get((void *)arr,i);
}
static const char *text(uintptr_t obj) {
    if (!obj) return "";
    if (!json_is_string((json_t *)obj)) fail("expected string");
    const char *s=json_string_value((void *)obj);
    if (strlen(s)!=(size_t)json_string_length((void *)obj)) fail("embedded NUL");
    return s;
}
int32_t same(uintptr_t obj,const char *s) { return !strcmp(text(obj),s); }
void emit(const void *p,size_t n) {
    if (n>64*1024*1024-buf.n) fail("record too large");
    if (buf.n+n>buf.cap) {
        buf.cap=2*(buf.n+n)+64;
        buf.p=resize(buf.p,buf.cap);
    }
    memcpy(buf.p+buf.n,p,n);
    buf.n+=n;
}
void literal(const char *s) { emit(s,strlen(s)); }
void value(uintptr_t obj) { literal(text(obj)); }
void octet(int32_t x) { unsigned char c=x;emit(&c,1); }
void store_row(uintptr_t key) {
    const char *word=text(key);
    if (!*word) fail("missing headword");
    if (strlen(word)>1048576) fail("headword too long");
    if (count==capacity) {
        capacity=capacity?capacity*2:4096;
        rows=resize(rows,capacity*sizeof *rows);
    }
    Row *r=&rows[count++];
    *r=(Row){strdup(word),line,buf.n,resize(NULL,buf.n)};
    if (!r->key) fail("out of memory");
    memcpy(r->data,buf.p,buf.n);
    buf.n=0;
}
static int compare(const void *a,const void *b) {
    const Row *x=a,*y=b;
    int order=strcmp(x->key,y->key);
    return order?order:(x->ordinal>y->ordinal)-(x->ordinal<y->ordinal);
}
int32_t sort_rows(void) {
    if (!count || count>INT32_MAX) fail("invalid entry count");
    qsort(rows,count,sizeof *rows,compare);
    return count;
}
int32_t same_key(int32_t i,int32_t j) {return !strcmp(rows[i].key,rows[j].key);}
void emit_key(int32_t i) {literal(rows[i].key);}
void emit_row(int32_t i) {
    emit(rows[i].data,rows[i].n);
    free(rows[i].data);
    free(rows[i].key);
}
void flush_bytes(void) {
    if (fwrite(buf.p,1,buf.n,stdout)!=buf.n) fail("write failure");
    buf.n=0;
}
void finish(int32_t titles) {
    if (fflush(stdout)) fail("flush failure");
    fprintf(stderr,"%zu rows, %zu selected, %d titles\n",line,count,titles);
    free(rows);
    free(buf.p);
}
uint32_t row_length(int32_t i) { return rows[i].n; }

// Kaikki annotations may contain strings, pairs, or objects.
void extras(uintptr_t obj, int tag, const char *key) {
    json_t *a=json_object_get((json_t *)obj,key),*v;
    if (json_is_string(a)) {
        if (json_string_length(a)) { octet(tag);value((uintptr_t)a);octet(0); }
        return;
    }
    size_t i;
    json_array_foreach(a,i,v) {
        if (tag==15) {
            const char *label=json_string_value(json_array_get(v,0)), *url=json_string_value(json_array_get(v,1));
            if (label && *label && url && *url) {
                octet(tag); literal(label); octet(9); literal(url); octet(0);
            }
            continue;
        }
        const char *word=json_is_string(v)?json_string_value(v):json_string_value(json_object_get(v,tag==13?"form":"word"));
        if (!word || !*word) continue;
        octet(tag);
        const char *lang=json_string_value(json_object_get(v,"lang"));
        if (lang) { literal(lang); literal(": "); }
        literal(word);
        json_t *tags=json_object_get(v,"tags");
        if (json_is_array(tags) && json_array_size(tags)) {
            literal(" (");
            size_t j;json_t *t;
            json_array_foreach(tags,j,t) { if (j) literal(", "); literal(text((uintptr_t)t)); }
            literal(")");
        }
        octet(0);
    }
}

// Keep named content outside the standard Kaikki fields. Preserve the source
// heading on each line so unrelated notes never lose their context.
static void other_line(const char *heading, json_t *v, unsigned depth) {
    if (depth > 32) fail("section nesting too deep");
    if (json_is_string(v)) {
        if (!json_string_length(v)) return;
        octet(16);
        literal(heading); literal(": "); value((uintptr_t)v); octet(0);
    } else if (json_is_array(v)) {
        size_t i; json_t *part;
        json_array_foreach(v,i,part) other_line(heading,part,depth+1);
    } else if (json_is_object(v)) {
        const char *name=json_string_value(json_object_get(v,"heading"));
        if (!name) name=json_string_value(json_object_get(v,"title"));
        if (name && *name) heading=name;
        const char *key; json_t *part;
        json_object_foreach(v,key,part) {
            if (!strcmp(key,"text") || !strcmp(key,"content") || !strcmp(key,"body") ||
                !strcmp(key,"word") || !strcmp(key,"term") || !strcmp(key,"sections") ||
                !strcmp(key,"paragraphs") || !strcmp(key,"lines") || !strcmp(key,"children")) {
                other_line(heading,part,depth+1);
            } else if (!name && (!strcmp(heading,"sections") || !strcmp(heading,"headings"))) {
                other_line(key,part,depth+1);
            }
        }
    }
}
void other(uintptr_t obj) {
    // Skip already consumed fields and extraction metadata, never match a
    // list of Wiktionary heading names.
    static const char *const consumed[]={
        "word","title","pos","lang","lang_code","senses","glosses","raw_glosses",
        "tags","raw_tags","links","etymology_text","etymology_links","sounds",
        "examples","synonyms","antonyms","usage_notes","notes","related","derived",
        "translations","references","forms","redirect","id","senseid","wikidata",
        "categories","topics","source","original_title","pos_title","pos_num",
        "etymology_number","wikipedia","redirects","lang_name",NULL
    };
    const char *key; json_t *v;
    json_object_foreach((json_t *)obj,key,v) {
        if (strstr(key,"_templates")) continue;
        size_t i=0;
        while (consumed[i] && strcmp(consumed[i],key)) ++i;
        if (!consumed[i]) other_line(key,v,0);
    }
}
