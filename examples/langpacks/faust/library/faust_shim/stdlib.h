/* Minimal freestanding <stdlib.h> + Faust C glue typedefs for wasm32-freestanding. */
#ifndef WASDON_FAUST_SHIM_STDLIB_H
#define WASDON_FAUST_SHIM_STDLIB_H

#include <stddef.h>
#include <stdint.h>

#ifndef NULL
#define NULL ((void *)0)
#endif

#ifndef FAUSTFLOAT
#define FAUSTFLOAT float
#endif

/* Faust C backend expects MetaGlue and UIGlue in scope. */
typedef void (*metaDeclareFun)(void *ui_interface, const char *key, const char *value);
typedef struct {
    void *metaInterface;
    metaDeclareFun declare;
} MetaGlue;

typedef void (*openTabBoxFun)(void *ui_interface, const char *label);
typedef void (*openHorizontalBoxFun)(void *ui_interface, const char *label);
typedef void (*openVerticalBoxFun)(void *ui_interface, const char *label);
typedef void (*closeBoxFun)(void *ui_interface);
typedef void (*addButtonFun)(void *ui_interface, const char *label, FAUSTFLOAT *zone);
typedef void (*addCheckButtonFun)(void *ui_interface, const char *label, FAUSTFLOAT *zone);
typedef void (*addVerticalSliderFun)(void *ui_interface, const char *label, FAUSTFLOAT *zone, FAUSTFLOAT init, FAUSTFLOAT min, FAUSTFLOAT max, FAUSTFLOAT step);
typedef void (*addHorizontalSliderFun)(void *ui_interface, const char *label, FAUSTFLOAT *zone, FAUSTFLOAT init, FAUSTFLOAT min, FAUSTFLOAT max, FAUSTFLOAT step);
typedef void (*addNumEntryFun)(void *ui_interface, const char *label, FAUSTFLOAT *zone, FAUSTFLOAT init, FAUSTFLOAT min, FAUSTFLOAT max, FAUSTFLOAT step);
typedef void (*addHorizontalBargraphFun)(void *ui_interface, const char *label, FAUSTFLOAT *zone, FAUSTFLOAT min, FAUSTFLOAT max);
typedef void (*addVerticalBargraphFun)(void *ui_interface, const char *label, FAUSTFLOAT *zone, FAUSTFLOAT min, FAUSTFLOAT max);
typedef void (*addSoundfileFun)(void *ui_interface, const char *label, const char *url, void **sf_zone);
typedef void (*declareFun)(void *ui_interface, FAUSTFLOAT *zone, const char *key, const char *value);

typedef struct {
    void *uiInterface;
    openTabBoxFun openTabBox;
    openHorizontalBoxFun openHorizontalBox;
    openVerticalBoxFun openVerticalBox;
    closeBoxFun closeBox;
    addButtonFun addButton;
    addCheckButtonFun addCheckButton;
    addVerticalSliderFun addVerticalSlider;
    addHorizontalSliderFun addHorizontalSlider;
    addNumEntryFun addNumEntry;
    addHorizontalBargraphFun addHorizontalBargraph;
    addVerticalBargraphFun addVerticalBargraph;
    addSoundfileFun addSoundfile;
    declareFun declare;
} UIGlue;

/* Stubs so unused newmydsp()/deletemydsp() compile; always allocate DSP structs statically. */
static inline void *calloc(size_t n, size_t size) {
    (void)n;
    (void)size;
    return NULL;
}

static inline void free(void *ptr) {
    (void)ptr;
}

static inline int abs(int x) {
    return x < 0 ? -x : x;
}

#endif /* WASDON_FAUST_SHIM_STDLIB_H */
