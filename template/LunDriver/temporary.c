/* Trusted syscall boundary for TemporaryPath. Every descendant is opened
 * relative to its already-open parent, without following symlinks. */
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/random.h>
#include <unistd.h>
#include <lean/lean.h>

enum { TEMP_READ, TEMP_WRITE, TEMP_DELETE };
enum { MAX_BYTES = 16 * 1024 * 1024 };

static const char *path_string(b_lean_obj_arg value) {
    const char *text = lean_string_cstr(value);
    return strlen(text) + 1 == lean_string_size(value) ? text : NULL;
}

static int valid_binding(const char *text) {
    return text && *text && text[strspn(text,
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")] == '\0';
}

static int valid_component(const char *text) {
    return text && *text && strcmp(text, ".") && strcmp(text, "..")
        && !strpbrk(text, "/\\");
}

static int descend(int parent, const char *name, int create) {
    if (create && mkdirat(parent, name, 0700) < 0 && errno != EEXIST)
        return -1;
    int child = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (child < 0)
        return -1;
    struct stat info;
    if (fstat(child, &info) < 0 || info.st_uid != geteuid() || (info.st_mode & 0022)) {
        close(child);
        return -1;
    }
    return child;
}

static lean_object *read_temporary(int parent, const char *name) {
    int file = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (file < 0)
        return NULL;
    struct stat info;
    lean_object *result = NULL;
    if (fstat(file, &info) < 0 || !S_ISREG(info.st_mode) || info.st_nlink != 1 ||
        info.st_size < 0 || info.st_size > MAX_BYTES)
        goto done;
    unsigned char buffer[8192];
    result = lean_alloc_sarray(1, 0, (size_t)info.st_size);
    for (;;) {
        ssize_t count = read(file, buffer, sizeof(buffer));
        if (count < 0 && errno == EINTR)
            continue;
        if (count == 0)
            break;
        size_t size = lean_sarray_size(result);
        if (count < 0 || size + (size_t)count > MAX_BYTES) {
            lean_dec(result);
            result = NULL;
            break;
        }
        size_t needed = size + (size_t)count;
        if (needed > lean_sarray_capacity(result)) {
            size_t capacity = needed > MAX_BYTES / 2 ? MAX_BYTES : needed * 2;
            lean_object *expanded = lean_alloc_sarray(1, size, capacity);
            memcpy(lean_sarray_cptr(expanded), lean_sarray_cptr(result), size);
            lean_dec(result);
            result = expanded;
        }
        memcpy(lean_sarray_cptr(result) + size, buffer, (size_t)count);
        lean_sarray_set_size(result, needed);
    }
done:
    close(file);
    return result;
}

static int write_temporary(int parent, const char *name, b_lean_obj_arg contents) {
    size_t size = lean_sarray_size(contents);
    if (size > MAX_BYTES)
        return -1;
    unsigned char random[16];
    if (getentropy(random, sizeof(random)) < 0)
        return -1;
    char staged[6 + 2 * sizeof(random)] = ".lun-";
    for (size_t i = 0; i < sizeof(random); i++)
        snprintf(staged + 5 + 2 * i, 3, "%02x", (unsigned)random[i]);
    int file = openat(parent, staged,
        O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (file < 0)
        return -1;
    size_t offset = 0;
    while (offset < size) {
        ssize_t count = write(file, lean_sarray_cptr(contents) + offset, size - offset);
        if (count < 0 && errno == EINTR)
            continue;
        if (count <= 0)
            break;
        offset += (size_t)count;
    }
    int closed = close(file);
    if (closed == 0 && offset == size && renameat(parent, staged, parent, name) == 0)
        return 0;
    unlinkat(parent, staged, 0);
    return -1;
}

/* The operator-selected root's parent may be a system symlink (e.g. /tmp
 * on macOS). The root itself may not be one. */
static int open_root(const char *root, int create) {
    if (!root)
        return -1;
    char *path = strdup(root);
    if (!path)
        return -1;
    size_t size = strlen(path);
    while (size > 1 && path[size - 1] == '/')
        path[--size] = '\0';
    char *leaf = strrchr(path, '/');
    int dir = -1;
    if (leaf && valid_component(leaf + 1)) {
        *leaf = '\0';
        int parent = open(leaf == path ? "/" : path, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        if (parent >= 0) {
            dir = descend(parent, leaf + 1, create);
            close(parent);
        }
    }
    free(path);
    return dir;
}

LEAN_EXPORT lean_obj_res lun_temporary_io(b_lean_obj_arg root, b_lean_obj_arg org,
        b_lean_obj_arg user, b_lean_obj_arg parts, uint8_t op, b_lean_obj_arg contents) {
    const char *organization = path_string(org);
    const char *actor = path_string(user);
    size_t count = lean_array_size(parts);
    if (!valid_binding(organization) || !valid_binding(actor) || !count || op > TEMP_DELETE)
        goto refused;
    for (size_t i = 0; i < count; i++)
        if (!valid_component(path_string(lean_array_uget_borrowed(parts, i))))
            goto refused;

    int dir = open_root(path_string(root), op == TEMP_WRITE);
    if (dir < 0)
        goto refused;
    for (size_t i = 0; i <= count; i++) {
        const char *name = i == 0 ? organization : i == 1 ? actor
            : path_string(lean_array_uget_borrowed(parts, i - 2));
        int child = descend(dir, name, op == TEMP_WRITE);
        close(dir);
        if (child < 0)
            goto refused;
        dir = child;
    }
    const char *name = path_string(lean_array_uget_borrowed(parts, count - 1));
    lean_object *result = NULL;
    switch (op) {
    case TEMP_READ:
        result = read_temporary(dir, name);
        break;
    case TEMP_WRITE:
        if (write_temporary(dir, name, contents) == 0)
            result = lean_alloc_sarray(1, 0, 0);
        break;
    case TEMP_DELETE:
        if (unlinkat(dir, name, 0) == 0)
            result = lean_alloc_sarray(1, 0, 0);
        break;
    }
    close(dir);
    if (result)
        return lean_io_result_mk_ok(result);

refused:
    return lean_io_result_mk_error(
        lean_mk_io_user_error(lean_mk_string("scoped temporary-file operation refused")));
}
