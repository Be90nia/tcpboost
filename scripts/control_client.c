/* control_client.c — tcp_mem 压力实验控制流 (prereg docs/prereg-socket-reserve-ab.md §2/§3)
 * 双模式: 默认=腿 A (autotune, 不设 socketopt); --reserve=腿 B (SO_SNDBUF=1MB 锁定 + SO_RESERVE_MEM=1MB 预扣)
 * 另有 --server 模式: 请求-响应的回显端 (guest 未必有 python3, C 兜底)。
 * 持久连接每 2s 一次小请求-响应; 输出每请求完成毫秒; FIN/RST/超时计断连事件并重连。
 * 编译: gcc -O2 -Wall -Wextra -o control_client control_client.c
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#ifndef SO_RESERVE_MEM
#define SO_RESERVE_MEM 73 /* v7.2 uapi asm-generic/socket.h 实测值; 老 glibc 头缺定义时兜底 */
#endif

/* 锁定值依据 prereg §3: 控制类单次 burst 上界 x4, 不按 BDP; SO_SNDBUF 显式设置 -> 内核记 2x 并上 SNDBUF_LOCK */
#define SNDBUF_BYTES (1 * 1024 * 1024)
#define RESERVE_BYTES (1 * 1024 * 1024)
#define REQ_INTERVAL_S 2
#define IO_TIMEOUT_S 5

static void sleep_ms(long long ms)
{
	struct timespec ts;
	ts.tv_sec = (time_t)(ms / 1000);
	ts.tv_nsec = (long)(ms % 1000) * 1000000L;
	nanosleep(&ts, NULL);
}

static long long mono_ms(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static int dial(const char *host, int port, int bind_port, int reserve)
{
	int s = socket(AF_INET, SOCK_STREAM, 0);
	if (s < 0) {
		perror("socket");
		return -1;
	}
	int one = 1;
	setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);

	if (bind_port > 0) {
		/* 固定本地端口: 供 ss -tm 'sport = :N' 精确定位 sndbuf 断言 */
		struct sockaddr_in l;
		memset(&l, 0, sizeof l);
		l.sin_family = AF_INET;
		l.sin_addr.s_addr = htonl(INADDR_ANY);
		l.sin_port = htons((unsigned short)bind_port);
		if (bind(s, (struct sockaddr *)&l, sizeof l) < 0) {
			perror("bind");
			close(s);
			return -1;
		}
	}
	if (reserve) {
		int sndbuf = SNDBUF_BYTES;
		int rmem = RESERVE_BYTES;
		int r1 = setsockopt(s, SOL_SOCKET, SO_SNDBUF, &sndbuf, sizeof sndbuf);
		int r2 = setsockopt(s, SOL_SOCKET, SO_RESERVE_MEM, &rmem, sizeof rmem);
		int cur = -1;
		socklen_t cl = sizeof cur;
		int r3 = getsockopt(s, SOL_SOCKET, SO_RESERVE_MEM, &cur, &cl);
		printf("RESERVE_CONST SO_RESERVE_MEM=%d sndbuf_set=%dB reserve_set=%dB\n",
		       SO_RESERVE_MEM, sndbuf, rmem);
		printf("RESERVE_SETSOCKOPT sndbuf_ret=%d reserve_ret=%d reserve_get_ret=%d reserve_get=%dB\n",
		       r1, r2, r3, r3 == 0 ? cur : -1);
		fflush(stdout);
	}
	struct timeval tv = { IO_TIMEOUT_S, 0 };
	setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
	setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);

	struct sockaddr_in a;
	memset(&a, 0, sizeof a);
	a.sin_family = AF_INET;
	a.sin_port = htons((unsigned short)port);
	if (inet_pton(AF_INET, host, &a.sin_addr) != 1) {
		fprintf(stderr, "EVENT bad_host %s\n", host);
		close(s);
		return -1;
	}
	if (connect(s, (struct sockaddr *)&a, sizeof a) < 0) {
		fprintf(stderr, "EVENT connect_fail errno=%d (%s)\n", errno, strerror(errno));
		close(s);
		return -1;
	}
	return s;
}

static int run_client(const char *host, int port, int bind_port, int reserve, int duration)
{
	unsigned seq = 0, ok = 0, disc = 0;
	long long max_ms = 0, sum_ms = 0;
	long long deadline_ms = mono_ms() + (long long)duration * 1000;
	int s = -1;

	while (mono_ms() < deadline_ms) {
		if (s < 0) {
			s = dial(host, port, bind_port, reserve);
			if (s < 0) {
				disc++;
				sleep_ms(REQ_INTERVAL_S * 1000);
				continue;
			}
			fprintf(stderr, "EVENT connected seq=%u reserve=%d\n", seq, reserve);
		}
		long long t0 = mono_ms();
		/* 先发后收: 请求-响应循环的发送半程 */
		if (write(s, "PING\n", 5) != 5) {
			fprintf(stderr, "EVENT write_fail seq=%u errno=%d (%s)\n", seq, errno, strerror(errno));
			close(s);
			s = -1;
			disc++;
			sleep_ms(REQ_INTERVAL_S * 1000);
			continue;
		}
		char resp[5];
		ssize_t got = 0;
		while (got < (ssize_t)sizeof resp) {
			ssize_t r = read(s, resp + got, sizeof resp - (size_t)got);
			if (r <= 0) {
				/* r=0 对端 FIN; r<0 RST/超时 — 都计断连事件 (H1 证据) */
				fprintf(stderr, "EVENT disconnect seq=%u errno=%d (%s)\n",
					seq, r < 0 ? errno : 0, r < 0 ? strerror(errno) : "peer_closed");
				close(s);
				s = -1;
				disc++;
				break;
			}
			got += r;
		}
		if (s < 0) {
			sleep_ms(REQ_INTERVAL_S * 1000);
			continue;
		}
		if (memcmp(resp, "PING\n", 5) != 0) {
			fprintf(stderr, "EVENT corrupt_echo seq=%u\n", seq);
			close(s);
			s = -1;
			disc++;
			sleep_ms(REQ_INTERVAL_S * 1000);
			continue;
		}
		long long ms = mono_ms() - t0;
		seq++;
		ok++;
		sum_ms += ms;
		if (ms > max_ms)
			max_ms = ms;
		printf("REQ seq=%u ms=%lld\n", seq, ms);
		long long next = t0 + REQ_INTERVAL_S * 1000;
		long long now = mono_ms();
		if (next > now)
			sleep_ms(next - now);
	}
	if (s >= 0)
		close(s);
	printf("SUMMARY leg=%s requests=%u ok=%u disconnects=%u max_ms=%lld avg_ms=%lld\n",
	       reserve ? "B" : "A", seq, ok, disc, max_ms, ok > 0 ? sum_ms / ok : -1);
	fflush(stdout);
	return 0;
}

static int run_server(int port)
{
	int s = socket(AF_INET, SOCK_STREAM, 0);
	if (s < 0) {
		perror("socket");
		return 1;
	}
	int one = 1;
	setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
	struct sockaddr_in a;
	memset(&a, 0, sizeof a);
	a.sin_family = AF_INET;
	a.sin_addr.s_addr = htonl(INADDR_ANY);
	a.sin_port = htons((unsigned short)port);
	if (bind(s, (struct sockaddr *)&a, sizeof a) < 0) {
		perror("bind");
		return 1;
	}
	if (listen(s, 16) < 0) {
		perror("listen");
		return 1;
	}
	fprintf(stderr, "SERVER listen port=%d\n", port);
	for (;;) {
		int c = accept(s, NULL, NULL);
		if (c < 0) {
			if (errno == EINTR)
				continue;
			perror("accept");
			break;
		}
		pid_t pid = fork();
		if (pid < 0) {
			perror("fork");
			close(c);
			continue;
		}
		if (pid == 0) {
			/* 子进程服务单连接: 并发 echo, A/B 控制流可同时在线 (正式轮 H1 A 腿可信采数的前提) */
			close(s);
			char buf[512];
			ssize_t r;
			while ((r = read(c, buf, sizeof buf)) > 0) {
				ssize_t off = 0;
				while (off < r) {
					ssize_t w = write(c, buf + off, (size_t)(r - off));
					if (w <= 0) {
						fprintf(stderr, "SERVER echo write fail fd=%d errno=%d\n", c, errno);
						off = r; /* 对端异常, 弃本连接 */
						break;
					}
					off += w;
				}
				if (off < r)
					break;
			}
			fprintf(stderr, "SERVER closed fd=%d (%s)\n", c, r == 0 ? "peer_eof" : "io_error");
			close(c);
			_exit(0);
		}
		close(c); /* 父进程继续 accept; SIGCHLD=SIG_IGN 自动收尸 */
	}
	close(s);
	return 0;
}

int main(int argc, char **argv)
{
	signal(SIGPIPE, SIG_IGN);
	signal(SIGCHLD, SIG_IGN); /* fork 服务端自动收尸 */
	setvbuf(stdout, NULL, _IOLBF, 0); /* REQ/RESERVE 行随写随落盘, 客户端被杀也有半程证据 */
	const char *host = "127.0.0.1";
	int port = 7600, bind_port = 0, duration = 120, reserve = 0, server = 0;

	for (int i = 1; i < argc; i++) {
		if (strcmp(argv[i], "--server") == 0)
			server = 1;
		else if (strcmp(argv[i], "--reserve") == 0)
			reserve = 1;
		else if (strcmp(argv[i], "--host") == 0 && i + 1 < argc)
			host = argv[++i];
		else if (strcmp(argv[i], "--port") == 0 && i + 1 < argc)
			port = atoi(argv[++i]);
		else if (strcmp(argv[i], "--bind-port") == 0 && i + 1 < argc)
			bind_port = atoi(argv[++i]);
		else if (strcmp(argv[i], "--duration") == 0 && i + 1 < argc)
			duration = atoi(argv[++i]);
		else {
			fprintf(stderr,
				"usage: %s [--server] [--reserve] [--host H] [--port N] [--bind-port N] [--duration SEC]\n",
				argv[0]);
			return 2;
		}
	}
	if (server)
		return run_server(port);
	if (bind_port == 0)
		bind_port = port + 1; /* 默认固定本地端口, 供 ss 定位 */
	return run_client(host, port, bind_port, reserve, duration);
}
