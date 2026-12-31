// Version parsing, kept free of Objective-C so it can be tested on its own.
#include <stdio.h>
#include <string.h>

typedef struct { unsigned part[3]; int prefixed; } WMFVersion;

static int digits(const char *s, int most) {
    int n = 0;
    while (n <= most && s[n] >= '0' && s[n] <= '9') n++;
    return n <= most ? n : 0;
}
// Accepts "25.1.80" and "2.25.1.80", and nothing else. Returns characters read, or 0.
static int parseVersion(const char *s, WMFVersion *out) {
    unsigned n[4]; int count = 0, at = 0;
    if (!s) return 0;
    for (;;) {
        int length = digits(s + at, 4);
        if (!length) return 0;
        n[count] = 0;
        while (length--) n[count] = n[count] * 10 + (unsigned)(s[at++] - '0');
        count++;
        if (s[at] != '.') break;
        if (count == 4) return 0;
        at++;
    }
    if (count == 4 && n[0] == 2) { memcpy(out->part, n + 1, sizeof out->part); out->prefixed = 1; }
    else if (count == 3 && n[0] != 2) { memcpy(out->part, n, sizeof out->part); out->prefixed = 0; }
    else return 0;
    return at;
}
static int compareVersions(const WMFVersion *a, const WMFVersion *b) {
    for (int i = 0; i < 3; i++) if (a->part[i] != b->part[i]) return a->part[i] < b->part[i] ? -1 : 1;
    return 0;
}
static void formatVersion(char *buffer, size_t size, const WMFVersion *v, int prefixed) {
    snprintf(buffer, size, "%s%u.%u.%u", prefixed ? "2." : "", v->part[0], v->part[1], v->part[2]);
}
