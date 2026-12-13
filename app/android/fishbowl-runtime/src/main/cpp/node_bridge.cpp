// node.h public entrypoint in the pinned nodejs-mobile build. No Node/V8
// internal ABI and no dependency on another C++ runtime in the JNI adapter.
#include <jni.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

namespace node { int Start(int argc, char* argv[]); }

extern "C" JNIEXPORT jint JNICALL
Java_com_aicompanion_fishbowl_PrivateNodeService_runNode(
        JNIEnv* env, jobject, jstring entry, jint socket_fd, jstring home) {
    const char* script = env->GetStringUTFChars(entry, nullptr);
    if (!script) return -1;
    const char* dir = env->GetStringUTFChars(home, nullptr);
    if (!dir) {
        env->ReleaseStringUTFChars(entry, script);
        return -1;
    }
    char fd[16];
    snprintf(fd, sizeof(fd), "%d", static_cast<int>(socket_fd));
    const int argc = 4;
    const char* source[argc] = {"node", script, fd, dir};
    size_t len = 0;
    for (const char* arg : source) len += strlen(arg) + 1;
    // libuv expects writable, contiguous argv memory with a final null pointer.
    char* storage = static_cast<char*>(malloc(len));
    char* args[argc + 1] = {};
    if (storage) {
        char* next = storage;
        for (int i = 0; i < argc; ++i) {
            args[i] = strcpy(next, source[i]);
            next += strlen(source[i]) + 1;
        }
    }
    env->ReleaseStringUTFChars(home, dir);
    env->ReleaseStringUTFChars(entry, script);
    if (!storage) return -1;
    if (chdir(args[3]) || setenv("HOME", args[3], 1) || setenv("DSH_HOME", args[3], 1)
        || setenv("TMPDIR", args[3], 1)) {
        free(storage);
        return -1;
    }
    // One invocation per private process. JS takes ownership of socket_fd.
    const int result = node::Start(argc, args);
    free(storage);
    return result;
}
