/* Minimal stand-in for a running Xournal++ process used by the integration
 * tests. The binary must be named "xournalpp" so /proc/<pid>/comm passes the
 * plugin's process-name check. It has no signal handlers and no reload
 * support; it just sleeps until SIGTERM/SIGKILL. */
#include <unistd.h>

int main(void)
{
    for (;;) {
        pause();
    }
    return 0;
}
