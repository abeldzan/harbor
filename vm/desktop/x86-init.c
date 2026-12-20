// The first program of an x86-64 desktop, from its initrd: the kernel is arm64, so before it can start any program of
// the machine's disk it has to know FEX, which translates them. Then it goes on with the disk as an initrd does, or
// with the installer's own initrd, which is put after this one.
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <unistd.h>

// The same as vm/guest/harbor-init registers in the Docker VM; see there for what the flags do.
static const char *const formats[] = {
    ":FEX-x86_64:M:0:\\x7fELF\\x02\\x01\\x01\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x02\\x00\\x3e\\x00:\\xff\\xff\\xff\\xff\\xff\\xfe\\xfe\\x00\\x00\\x00\\x00\\xff\\xff\\xff\\xff\\xff\\xfe\\xff\\xff\\xff:/fex:POCF",
    ":FEX-x86:M:0:\\x7fELF\\x01\\x01\\x01\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x02\\x00\\x03\\x00:\\xff\\xff\\xff\\xff\\xff\\xfe\\xfe\\x00\\x00\\x00\\x00\\xff\\xff\\xff\\xff\\xff\\xfe\\xff\\xff\\xff:/fex:POCF",
};

static int fail(const char *what) {
    printf("harbor: %s: %s\n", what, strerror(errno));
    sync();
    return 1;  // the kernel stops: there is nothing else to run
}

int main(int argc, char **argv) {
    char line[4096] = "", *device = NULL, *type = "ext4", *options = "";
    mkdir("/proc", 0755); mkdir("/dev", 0755); mkdir("/root", 0755);
    if (mount("proc", "/proc", "proc", MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL)) return fail("/proc");
    if (mount("dev", "/dev", "devtmpfs", MS_NOSUID, "mode=755")) return fail("/dev");
    if (mount("binfmt_misc", "/proc/sys/fs/binfmt_misc", "binfmt_misc", MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL)) return fail("binfmt_misc");
    for (int k = 0; k < 2; k++) {
        FILE *f = fopen("/proc/sys/fs/binfmt_misc/register", "w");
        if (!f || fputs(formats[k], f) < 0 || fclose(f)) return fail("registering FEX");
    }
    // An update of systemd runs systemd-binfmt, which forgets every format: no program would start any more. It leaves
    // them alone when it can't write here.
    if (mount(NULL, "/proc/sys/fs/binfmt_misc", NULL, MS_REMOUNT | MS_BIND | MS_RDONLY | MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL)) return fail("keeping FEX registered");
    if (!access("/init", X_OK)) {
        argv[0] = "/init";
        execv(argv[0], argv);
        return fail(argv[0]);
    }
    FILE *f = fopen("/proc/cmdline", "r");
    if (!f || !fgets(line, sizeof line, f)) return fail("/proc/cmdline");
    fclose(f);
    for (char *w = strtok(line, " \n"); w; w = strtok(NULL, " \n")) {
        if (!strncmp(w, "root=", 5)) device = w + 5;
        if (!strncmp(w, "rootfstype=", 11)) type = w + 11;
        if (!strncmp(w, "rootflags=", 10)) options = w + 10;
    }
    if (!device) return errno = EINVAL, fail("root=");
    // The disk may not be there yet.
    for (int k = 0; mount(device, "/root", type, 0, options); k++) {
        if (k == 100) return fail(device);
        usleep(50000);
    }
    // binfmt_misc goes along in /proc.
    if (mount("/dev", "/root/dev", NULL, MS_MOVE, NULL) || mount("/proc", "/root/proc", NULL, MS_MOVE, NULL)) return fail("moving /dev and /proc");
    if (chdir("/root") || mount(".", "/", NULL, MS_MOVE, NULL) || chroot(".") || chdir("/")) return fail("changing to the disk");
    argv[0] = "/sbin/init";
    execv(argv[0], argv);
    return fail(argv[0]);
}
