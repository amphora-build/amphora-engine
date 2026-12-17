#include <windows.h>
#include <stdio.h>
#include <stdint.h>

static double now_us(void) {
    LARGE_INTEGER f, t;
    QueryPerformanceFrequency(&f);
    QueryPerformanceCounter(&t);
    return (double)t.QuadPart * 1e6 / (double)f.QuadPart;
}

typedef struct {
    HANDLE ev_a, ev_b;
    int rounds;
} PingPongArgs;

static DWORD WINAPI pingpong_thread(LPVOID arg) {
    PingPongArgs *a = (PingPongArgs *)arg;
    for (int i = 0; i < a->rounds; i++) {
        WaitForSingleObject(a->ev_a, INFINITE);
        SetEvent(a->ev_b);
    }
    return 0;
}

typedef struct {
    HANDLE wake_ev;
    HANDLE ack_ev;
    int rounds;
} MultiArgs;

static DWORD WINAPI multi_waker(LPVOID arg) {
    MultiArgs *a = (MultiArgs *)arg;
    for (int i = 0; i < a->rounds; i++) {
        WaitForSingleObject(a->ack_ev, INFINITE);
        SetEvent(a->wake_ev);
    }
    return 0;
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    const int N_UNCONT = 50000;
    const int N_CONT = 10000;
    double t0, dt;

    /* 1. Uncontended auto-event Set + Wait */
    HANDLE ev = CreateEventA(NULL, FALSE, FALSE, NULL);
    t0 = now_us();
    for (int i = 0; i < N_UNCONT; i++) {
        SetEvent(ev);
        WaitForSingleObject(ev, INFINITE);
    }
    dt = now_us() - t0;
    printf("uncontended_event_pair   : %7.3f us/pair  (%d rounds, %.1f ms)\n", dt / N_UNCONT, N_UNCONT, dt / 1000.0);
    CloseHandle(ev);

    /* 2. Uncontended mutex Wait + Release */
    HANDLE mtx = CreateMutexA(NULL, FALSE, NULL);
    t0 = now_us();
    for (int i = 0; i < N_UNCONT; i++) {
        WaitForSingleObject(mtx, INFINITE);
        ReleaseMutex(mtx);
    }
    dt = now_us() - t0;
    printf("uncontended_mutex_pair   : %7.3f us/pair  (%d rounds, %.1f ms)\n", dt / N_UNCONT, N_UNCONT, dt / 1000.0);
    CloseHandle(mtx);

    /* 3. Uncontended semaphore Release + Wait */
    HANDLE sem = CreateSemaphoreA(NULL, 0, 100, NULL);
    t0 = now_us();
    for (int i = 0; i < N_UNCONT; i++) {
        ReleaseSemaphore(sem, 1, NULL);
        WaitForSingleObject(sem, INFINITE);
    }
    dt = now_us() - t0;
    printf("uncontended_sem_pair     : %7.3f us/pair  (%d rounds, %.1f ms)\n", dt / N_UNCONT, N_UNCONT, dt / 1000.0);
    CloseHandle(sem);

    /* 4. Contended 2-thread event ping-pong */
    PingPongArgs pp = {
        .ev_a = CreateEventA(NULL, FALSE, FALSE, NULL),
        .ev_b = CreateEventA(NULL, FALSE, FALSE, NULL),
        .rounds = N_CONT,
    };
    HANDLE th = CreateThread(NULL, 0, pingpong_thread, &pp, 0, NULL);
    t0 = now_us();
    for (int i = 0; i < N_CONT; i++) {
        SetEvent(pp.ev_a);
        WaitForSingleObject(pp.ev_b, INFINITE);
    }
    dt = now_us() - t0;
    WaitForSingleObject(th, INFINITE);
    CloseHandle(th);
    CloseHandle(pp.ev_a);
    CloseHandle(pp.ev_b);
    printf("contended_event_pingpong : %7.3f us/round (%d rounds, %.1f ms)\n", dt / N_CONT, N_CONT, dt / 1000.0);

    /* 5. Multi-object WaitForMultipleObjects (8 events, WaitAny via fsync_wtab) */
    HANDLE evs[8];
    for (int i = 0; i < 8; i++) evs[i] = CreateEventA(NULL, FALSE, FALSE, NULL);
    HANDLE ack = CreateEventA(NULL, FALSE, FALSE, NULL);
    MultiArgs ma = { .wake_ev = evs[5], .ack_ev = ack, .rounds = N_CONT };
    th = CreateThread(NULL, 0, multi_waker, &ma, 0, NULL);
    t0 = now_us();
    for (int i = 0; i < N_CONT; i++) {
        SetEvent(ack);
        DWORD r = WaitForMultipleObjects(8, evs, FALSE, INFINITE);
        if (r != WAIT_OBJECT_0 + 5) { printf("FAIL multi r=%lu\n", r); return 1; }
    }
    dt = now_us() - t0;
    WaitForSingleObject(th, INFINITE);
    CloseHandle(th);
    CloseHandle(ack);
    for (int i = 0; i < 8; i++) CloseHandle(evs[i]);
    printf("multi8_waitany_pingpong  : %7.3f us/round (%d rounds, %.1f ms)\n", dt / N_CONT, N_CONT, dt / 1000.0);

    /* 6. Uncontended WaitAll (4 events) */
    HANDLE aevs[4];
    for (int i = 0; i < 4; i++) aevs[i] = CreateEventA(NULL, FALSE, FALSE, NULL);
    t0 = now_us();
    for (int i = 0; i < N_CONT; i++) {
        for (int j = 0; j < 4; j++) SetEvent(aevs[j]);
        DWORD r = WaitForMultipleObjects(4, aevs, TRUE, INFINITE);
        if (r != WAIT_OBJECT_0) { printf("FAIL waitall r=%lu\n", r); return 1; }
    }
    dt = now_us() - t0;
    for (int i = 0; i < 4; i++) CloseHandle(aevs[i]);
    printf("uncontended_waitall_4    : %7.3f us/round (%d rounds, %.1f ms)\n", dt / N_CONT, N_CONT, dt / 1000.0);

    return 0;
}
