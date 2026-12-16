// A slot of the render server (ADR-0255). The bundle identifier in its own plist section gives it a container of its
// own, and the server it runs inherits that sandbox.
#include <limits.h>
#include <mach-o/dyld.h>
#include <string.h>
#include <unistd.h>

int
main(int argc, char **argv)
{
    char path[PATH_MAX];
    uint32_t size = sizeof(path);
    if (argc < 1 || _NSGetExecutablePath(path, &size))
        return 70;
    char *name = strrchr(path, '/');
    if (!name || strlcpy(name + 1, "virgl_render_server", sizeof(path) - (size_t)(name + 1 - path)) >=
                     sizeof(path) - (size_t)(name + 1 - path))
        return 70;
    argv[0] = path;
    execv(path, argv);
    return 71;
}
