// 폰 오프라인 라포: 앱에 넣은 Python(libpython3.14.so)으로 server.py 를 돌리는 작은 연결부.
// PyService(따로 떨어진 :py 프로세스)가 부른다. 끝나면 그 프로세스째 내려서 메모리를 모두 돌려준다.
// 출력(print·오류)은 logcat 의 RappoPy 로 보낸다 — adb logcat -s RappoPy
#include <android/log.h>
#include <errno.h>
#include <jni.h>
#include <pthread.h>
#include <Python.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static int log_pipe[2] = {-1, -1};

static void *log_thread(void *arg) {
    (void)arg;
    char buf[4000];
    ssize_t n;
    while ((n = read(log_pipe[0], buf, sizeof buf - 1)) > 0) {
        buf[n] = '\0';
        __android_log_write(ANDROID_LOG_INFO, "RappoPy", buf);
    }
    return NULL;
}

static void to_logcat(void) {
    if (log_pipe[0] >= 0 || pipe(log_pipe)) return;
    setvbuf(stdout, NULL, _IOLBF, 0);
    setvbuf(stderr, NULL, _IONBF, 0);
    dup2(log_pipe[1], STDOUT_FILENO);
    dup2(log_pipe[1], STDERR_FILENO);
    pthread_t t;
    if (pthread_create(&t, NULL, log_thread, NULL) == 0) pthread_detach(t);
}

static jint fail(JNIEnv *env, PyStatus st) {
    __android_log_print(ANDROID_LOG_ERROR, "RappoPy", "Python 을 띄우지 못했어요: %s", st.err_msg ? st.err_msg : "?");
    (void)env;
    return 120;
}

/** home: 표준 라이브러리를 풀어 둔 곳 (home/lib/python3.14), args: python 에 넘길 인자 (예: -u server.py). 끝날 때까지 돌아오지 않는다. */
JNIEXPORT jint JNICALL Java_app_rappo_android_PyService_run(JNIEnv *env, jclass cls, jstring home, jobjectArray args) {
    (void)cls;
    to_logcat();
    const char *h = (*env)->GetStringUTFChars(env, home, NULL);
    jsize argc = (*env)->GetArrayLength(env, args);
    char *argv[argc + 2];
    argv[0] = "python3";
    for (jsize i = 0; i < argc; i++) {
        jstring a = (jstring)(*env)->GetObjectArrayElement(env, args, i);
        argv[i + 1] = strdup((*env)->GetStringUTFChars(env, a, NULL));
    }
    argv[argc + 1] = NULL;

    PyConfig c;
    PyStatus st;
    PyConfig_InitPythonConfig(&c);
    c.write_bytecode = 1;              // 두 번째부터는 .pyc 로 빨리 뜬다
    c.install_signal_handlers = 1;
    if (PyStatus_Exception(st = PyConfig_SetBytesArgv(&c, argc + 1, argv))) return fail(env, st);
    if (PyStatus_Exception(st = PyConfig_SetBytesString(&c, &c.home, h))) return fail(env, st);
    (*env)->ReleaseStringUTFChars(env, home, h);
    if (PyStatus_Exception(st = Py_InitializeFromConfig(&c))) return fail(env, st);
    PyConfig_Clear(&c);
    return Py_RunMain();
}
