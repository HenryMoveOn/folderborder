// Small on-device inspector: dumps ObjC classes/methods of a Mach-O, or prints a plist.
// Built and signed locally for analysis only; never packaged.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <CoreFoundation/CoreFoundation.h>

static uint8_t *g_base;
static size_t g_size;
static struct segment_command_64 *g_segs;
static int g_nsegs;

static uint8_t *at(uint64_t addr) {
    if (addr >= g_size) return NULL;
    return g_base + addr;
}
// image-relative vmaddr -> file offset
static uint8_t *vmaddr_to_ptr(uint64_t addr) {
    for (int i = 0; i < g_nsegs; i++) {
        struct segment_command_64 *s = &g_segs[i];
        if (addr >= s->vmaddr && addr < s->vmaddr + s->vmsize)
            return g_base + s->fileoff + (addr - s->vmaddr);
    }
    return NULL;
}

static void print_plist(CFPropertyListRef pl, int depth) {
    char pad[64];
    int n = depth * 2; if (n > 60) n = 60;
    memset(pad, ' ', n); pad[n] = 0;
    CFTypeID t = CFGetTypeID(pl);
    if (t == CFDictionaryGetTypeID()) {
        printf("%s{\n", pad);
        CFIndex c = CFDictionaryGetCount(pl);
        const void **keys = malloc(sizeof(void*) * (c ? c : 1));
        const void **vals = malloc(sizeof(void*) * (c ? c : 1));
        CFDictionaryGetKeysAndValues(pl, keys, vals);
        for (CFIndex i = 0; i < c; i++) {
            char kb[1024];
            if (CFGetTypeID(keys[i]) == CFStringGetTypeID())
                CFStringGetCString(keys[i], kb, sizeof kb, kCFStringEncodingUTF8);
            else snprintf(kb, sizeof kb, "<key?>");
            printf("%s  %s: ", pad, kb);
            CFTypeID vt = CFGetTypeID(vals[i]);
            if (vt == CFDictionaryGetTypeID() || vt == CFArrayGetTypeID()) {
                printf("\n");
                print_plist(vals[i], depth + 2);
            } else {
                char vb[1024];
                if (vt == CFStringGetTypeID())
                    CFStringGetCString(vals[i], vb, sizeof vb, kCFStringEncodingUTF8);
                else if (vt == CFBooleanGetTypeID())
                    snprintf(vb, sizeof vb, "%s", CFBooleanGetValue(vals[i]) ? "true" : "false");
                else snprintf(vb, sizeof vb, "<?>");
                if (vt == CFNumberGetTypeID()) {
                    long lg = 0; CFNumberGetValue(vals[i], kCFNumberLongType, &lg);
                    printf("%ld\n", lg);
                } else printf("%s\n", vb);
            }
        }
        free((void*)keys); free((void*)vals);
        printf("%s}\n", pad);
    } else if (t == CFArrayGetTypeID()) {
        printf("%s[\n", pad);
        CFIndex c = CFArrayGetCount(pl);
        for (CFIndex i = 0; i < c; i++) print_plist(CFArrayGetValueAtIndex(pl, i), depth + 1);
        printf("%s]\n", pad);
    } else {
        printf("%s<scalar>\n", pad);
    }
}

static void dump_objc(void) {
    struct mach_header_64 *mh = (struct mach_header_64 *)g_base;
    if (mh->magic != MH_MAGIC_64) { printf("not a 64-bit mach header\n"); return; }
    uint8_t *lc = g_base + sizeof(*mh);
    struct section_64 *classlist = NULL;
    g_segs = calloc(mh->ncmds, sizeof(struct segment_command_64));
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        struct load_command *cmd = (struct load_command *)lc;
        if (cmd->cmd == LC_SEGMENT_64) {
            struct segment_command_64 *sc = (struct segment_command_64 *)lc;
            g_segs[g_nsegs++] = *sc;
            struct section_64 *sec = (struct section_64 *)(lc + sizeof(*sc));
            for (uint32_t j = 0; j < sc->nsects; j++) {
                if (!strcmp(sec[j].sectname, "__objc_classlist")) classlist = &sec[j];
            }
        }
        lc += cmd->cmdsize;
    }
    if (!classlist) { printf("no __objc_classlist\n"); return; }
    uint64_t count = classlist->size / 8;
    uint8_t *entries = vmaddr_to_ptr(classlist->addr);
    for (uint64_t i = 0; i < count; i++) {
        uint64_t clsAddr = ((uint64_t *)entries)[i];
        uint8_t *cls = vmaddr_to_ptr(clsAddr);
        if (!cls) continue;
        uint64_t superAddr = ((uint64_t *)(cls + 8))[0];
        uint64_t dataAddr = ((uint64_t *)(cls + 32))[0];
        if (dataAddr & 1) dataAddr &= ~(uint64_t)1; // swift/data flags
        uint8_t *ro = vmaddr_to_ptr(dataAddr);
        if (!ro) continue;
        uint64_t nameAddr = ((uint64_t *)(ro + 24))[0];
        uint64_t methAddr = ((uint64_t *)(ro + 32))[0];
        char *name = (char *)vmaddr_to_ptr(nameAddr);
        char *sname = NULL;
        if (superAddr) {
            uint8_t *scls = vmaddr_to_ptr(superAddr);
            if (scls) {
                uint64_t sdata = ((uint64_t *)(scls + 32))[0]; sdata &= ~(uint64_t)1;
                uint8_t *sro = vmaddr_to_ptr(sdata);
                if (sro) sname = (char *)vmaddr_to_ptr(((uint64_t *)(sro + 24))[0]);
            }
        }
        printf("class %s : %s\n", name ? name : "?", sname ? sname : "?");
        if (methAddr) {
            uint8_t *ml = vmaddr_to_ptr(methAddr);
            if (ml) {
                uint32_t entsize = ((uint32_t *)ml)[0];
                uint32_t mcount = ((uint32_t *)ml)[1];
                int rel = (entsize & 0x80000000u) != 0;
                uint32_t stride = entsize & 0xfffcu;
                if (stride == 0) stride = 24;
                uint8_t *p = ml + 8;
                for (uint32_t k = 0; k < mcount; k++, p += stride) {
                    char *mname = NULL; char *types = NULL;
                    if (rel) {
                        int32_t o1 = ((int32_t *)p)[0];
                        uint64_t saddr = ((uint64_t *)(p + 4))[0] + (uint64_t)(p + 4);
                        (void)o1;
                        mname = (char *)vmaddr_to_ptr(saddr);
                        uint64_t taddr = ((uint64_t *)(p + 12))[0] + (uint64_t)(p + 12);
                        types = (char *)vmaddr_to_ptr(taddr);
                    } else {
                        uint64_t naddr = ((uint64_t *)p)[0];
                        uint64_t taddr = ((uint64_t *)p)[1];
                        mname = (char *)vmaddr_to_ptr(naddr);
                        types = (char *)vmaddr_to_ptr(taddr);
                    }
                    printf("    - %s %s\n", mname ? mname : "?", types ? types : "?");
                }
            }
        }
    }
}

int main(int argc, char **argv) {
    if (argc < 2) { fprintf(stderr, "usage: inspect <file>\n"); return 2; }
    FILE *f = fopen(argv[1], "rb");
    if (!f) { perror("open"); return 1; }
    fseek(f, 0, SEEK_END);
    g_size = (size_t)ftell(f);
    fseek(f, 0, SEEK_SET);
    g_base = malloc(g_size);
    if (fread(g_base, 1, g_size, f) != g_size) { fprintf(stderr, "read\n"); return 1; }
    fclose(f);

    if (g_size >= 8 && (*(uint32_t *)g_base == FAT_MAGIC || *(uint32_t *)g_base == FAT_CIGAM)) {
        struct fat_header *fh = (struct fat_header *)g_base;
        struct fat_arch *fa = (struct fat_arch *)(g_base + sizeof(*fh));
        uint32_t n = OSSwapBigToHostInt32(fh->nfat_arch);
        uint64_t shift = 0, ssize = 0;
        for (uint32_t i = 0; i < n; i++) {
            int cputype = (int)OSSwapBigToHostInt32(fa[i].cputype);
            printf("slice %d: cputype=%d offset=%u size=%u\n", i, cputype,
                   OSSwapBigToHostInt32(fa[i].offset), OSSwapBigToHostInt32(fa[i].size));
            if (cputype == CPU_TYPE_ARM64) {
                shift = OSSwapBigToHostInt32(fa[i].offset);
                ssize = OSSwapBigToHostInt32(fa[i].size);
            }
        }
        if (shift) { g_base += shift; g_size = (size_t)ssize; }
    }

    // plist?
    CFDataRef data = CFDataCreate(NULL, g_base, g_size);
    CFPropertyListRef pl = CFPropertyListCreateWithData(NULL, data, kCFPropertyListImmutable, NULL, NULL);
    if (pl && (CFGetTypeID(pl) == CFDictionaryGetTypeID() || CFGetTypeID(pl) == CFArrayGetTypeID())) {
        print_plist(pl, 0);
        return 0;
    }
    dump_objc();
    return 0;
}
