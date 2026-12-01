/* SPDX-License-Identifier: Apache-2.0 */
/*
 * Minimal vrpathreg.exe compatibility shim for the Wine prefix shadow dir.
 * The utility checks "show" output for ETDriver/BeyondEyetracking tokens.
 * Native registration is managed by scripts/install.sh and scripts/openvrpaths.py.
 */
#include <stdio.h>
#include <string.h>

int main(int argc, char **argv)
{
    if (argc < 2 || strcmp(argv[1], "show") == 0) {
        if (printf("External Drivers:\n"
                   "  /path/to/ETDriver\n"
                   "  BeyondEyetracking\n") < 0)
            return 1;
        return (fflush(stdout) == EOF || ferror(stdout)) ? 1 : 0;
    }
    if (strcmp(argv[1], "adddriver") == 0 || strcmp(argv[1], "removedriver") == 0)
        return 0;
    return 1;
}
