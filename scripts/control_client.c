/* control_client.c — 类别 tin A/B 控制流角色 (prereg docs/prereg-qdisc-tin-ab.md §2)
 * 派生自 ci/socket-reserve-ab 分支同名文件 (R4 态: fork 并发服务端/PING 发送半程/行缓冲)。
 * 本实验新增: --tos (IP_TOS=CS6 0xC0 -> cake diffserv3 DSCP->Latency tin) 与
 *   --priority <classid> (SO_PRIORITY -> skb->priority -> cake TC_H_MIN->tin_order[2]) 双打标模式;
 *   REQ 行追加 t=<epoch> 墙钟时间戳 (H0 gate 挤压签名: 延迟与数据流批窗口相关性)。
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

static int dial(const char *host, int port, int bind_port, int tos, int priority)
{
	int s = socket(AF_INET, SOCK_STREAM, 0);
	if (s < 0) {
		perror("socket");
		return -1;
	}
	int one = 1;
	setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);

	if (bind_port > 0) {
		/* 固定本地端口: 供 ss -tm 'sport = :N' 精确定位 (调试用) */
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
	if (tos >= 0) {
		if (setsockopt(s, IPPROTO_IP, IP_TOS, &tos, sizeof tos) < 0)
			fprintf(stderr, "EVENT tos_fail errno=%d (%s)\n", errno, strerror(errno));
	}
	if (priority > 0) {
		/* skb->priority 继承自 sk_priority; cake 按 TC_H_MIN(priority)->tin_order[priority-1] 分 tin */
		if (setsockopt(s, SOL_SOCKET, SO_PRIORITY, &priority, sizeof priority) < 0)
			fprintf(stderr, "EVENT priority_fail errno=%d (%s)\n", errno, strerror(errno));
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

static int run_client(const char *host, int port, int bind_port, int tos, int priority, int duration)
{
	unsigned seq = 0, ok = 0, disc = 0;
	long long max_ms = 0, sum_ms = 0;
	long long deadline_ms = mono_ms() + (long long)duration * 1000;
	int s = -1;

	while (mono_ms() < deadline_ms) {
		if (s < 0) {
			s = dial(host, port, bind_port, tos, priority);
			if (s < 0) {
				disc++;
				sleep_ms(REQ_INTERVAL_S * 1000);
				continue;
			}
			fprintf(stderr, "EVENT connected seq=%u tos=0x%02x priority=%d\n", seq, tos < 0 ? 0 : tos, priority);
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
				/* r=0 对端 FIN; r<0 RST/超时 — 都计断连事件 */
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
		printf("REQ seq=%u ms=%lld t=%ld\n", seq, ms, time(NULL));
		long long next = t0 + REQ_INTERVAL_S * 1000;
		long long now = mono_ms();
		if (next > now)
			sleep_ms(next - now);
	}
	if (s >= 0)
		close(s);
	printf("SUMMARY requests=%u ok=%u disconnects=%u max_ms=%lld avg_ms=%lld\n",
	       seq, ok, disc, max_ms, ok > 0 ? sum_ms / ok : -1);
	fflush(stdout);
	return 0;
}

static int run_server(int port, int tos, int priority)
{
	int s = socket(AF_INET, SOCK_STREAM, 0);
	if (s < 0) {
		perror("socket");
		return 1;
	}
	int one = 1;
	setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
	/* 服务端 socket 打标: echo 响应才是过瓶颈 qdisc 的方向 (请求走 ve_s ingress 不经 cake);
	 * IP_TOS/SO_PRIORITY 在 listen socket 上设置, accept 出的子连接继承 (inet_csk_clone) */
	if (tos >= 0) {
		if (setsockopt(s, IPPROTO_IP, IP_TOS, &tos, sizeof tos) < 0)
			fprintf(stderr, "EVENT tos_fail errno=%d (%s)\n", errno, strerror(errno));
	}
	if (priority > 0) {
		if (setsockopt(s, SOL_SOCKET, SO_PRIORITY, &priority, sizeof priority) < 0)
			fprintf(stderr, "EVENT priority_fail errno=%d (%s)\n", errno, strerror(errno));
	}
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
			/* 子进程服务单连接: 并发 echo, 多控制流可同时在线 (socket-reserve 正式轮遗留修复) */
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
	setvbuf(stdout, NULL, _IOLBF, 0); /* REQ 行随写随落盘, 客户端被杀也有半程证据 */
	const char *host = "127.0.0.1";
	int port = 7600, bind_port = 0, duration = 120, tos = -1, priority = 0, server = 0;

	for (int i = 1; i < argc; i++) {
		if (strcmp(argv[i], "--server") == 0)
			server = 1;
		else if (strcmp(argv[i], "--tos") == 0)
			tos = 0xC0; /* CS6: cake diffserv3 DSCP 表 -> Latency tin (prereg §2) */
		else if (strcmp(argv[i], "--priority") == 0 && i + 1 < argc)
			priority = atoi(argv[++i]); /* skb->priority classid TC_H_MIN -> tin_order[priority-1] */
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
				"usage: %s [--server] [--tos] [--priority N] [--host H] [--port N] [--bind-port N] [--duration SEC]\n",
				argv[0]);
			return 2;
		}
	}
	if (server) {
		printf("MARK server tos=0x%02x priority=%d\n", tos < 0 ? 0 : tos, priority);
		return run_server(port, tos, priority);
	}
	if (bind_port == 0)
		bind_port = port + 1;
	printf("MARK tos=0x%02x priority=%d\n", tos < 0 ? 0 : tos, priority);
	return run_client(host, port, bind_port, tos, priority, duration);
}
