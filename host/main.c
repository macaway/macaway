/*
 * wulkan-host: runs the Vulkan commands of the VM with the host's Vulkan driver.
 *
 * Connects to the wulkand daemon in the VM through the Unix socket that libkrun maps to
 * its vsock port, maps the memory it shares with the VM (a file in the pool directory, on
 * macOS shared memory in its place), and runs one Venus context (a thread) per guest process.
 *
 * Ported from the Windows host in github.com/weaselway/wulkand (host/main.c).
 */
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

#include "vkr_context.h"

#include "venus_hw.h"
#include "wk_pool.h"
#ifdef __APPLE__
#include <mach/mach.h>
#include <pthread/qos.h>
#include "wk_surface.h"
#endif
#include "proto/wulkan_proto.h"

#define SOCK_PATH "vsock-wulkan.sock" /* vm.c maps it to the guest's vsock port 6432 */
#define SURFACE_SOCK_PATH "wulkan-surfaces.sock" /* for the viewer, macOS only */

static int sock = -1;
static pthread_mutex_t send_lock = PTHREAD_MUTEX_INITIALIZER;
static char pool_path[4096];
static char pool_shm[32]; /* macOS only */

static void
log_line(UNUSED enum virgl_log_level_flags level, const char *msg, UNUSED void *data)
{
   const size_t len = strlen(msg);
   fprintf(stderr, "%s%s", msg, len && msg[len - 1] == '\n' ? "" : "\n");
}

/* Other threads may still use everything, so no cleanup but the pool file: wulkand makes a
 * new one for each connection.
 */
static __attribute__((noreturn)) void
quit(int status, const char *what)
{
   fprintf(stderr, "wulkan-host: %s\n", what);
   if (pool_path[0])
      unlink(pool_path);
   if (pool_shm[0])
      shm_unlink(pool_shm); /* libkrun does this when the guest first maps it */
   _exit(status);
}

static bool
recv_all(void *buf, size_t len)
{
   for (char *p = buf; len;) {
      const ssize_t n = recv(sock, p, len, 0);
      if (n < 0 && errno == EINTR)
         continue;
      if (n <= 0)
         return false;
      p += n;
      len -= n;
   }
   return true;
}

static void
send_all(const void *buf, size_t len)
{
   for (const char *p = buf; len;) {
      const ssize_t n = send(sock, p, len, 0);
      if (n < 0 && errno == EINTR)
         continue;
      if (n <= 0)
         quit(1, "send failed");
      p += n;
      len -= n;
   }
}

static void
send_msg(struct wk_msg msg, const void *payload)
{
   pthread_mutex_lock(&send_lock);
   send_all(&msg, sizeof(msg));
   send_all(payload, msg.len);
   pthread_mutex_unlock(&send_lock);
}

static void
retire_fence(uint32_t ctx_id, uint32_t ring, uint64_t fence_id)
{
   send_msg((struct wk_msg){ .type = WK_FENCE, .ctx = ctx_id, .ring = ring, .seq = fence_id },
            NULL);
}

/* resources, shared by all contexts */

struct resource {
   atomic_int refs;
   uint64_t size;
   struct virgl_context_blob blob;
};

static pthread_mutex_t resources_lock = PTHREAD_MUTEX_INITIALIZER;
static struct hash_table *resources; /* id to struct resource, owns one reference */
static struct hash_table *contexts;  /* id to struct context, used by the reader only */

static void
resource_unref(struct resource *res)
{
   if (!res || atomic_fetch_sub(&res->refs, 1) > 1)
      return;
   wk_block_unref(res->blob.block);
   if (res->blob.type == VIRGL_RESOURCE_FD_OPAQUE)
      vkr_shared_close(res->blob.shared);
   free(res);
}

static void
table_insert(struct hash_table *table, uint32_t id, void *data)
{
   _mesa_hash_table_insert(table, (void *)(uintptr_t)id, data);
}

static void *
table_find(struct hash_table *table, uint32_t id, bool remove)
{
   struct hash_entry *entry = _mesa_hash_table_search(table, (void *)(uintptr_t)id);
   void *data = entry ? entry->data : NULL;
   if (entry && remove)
      _mesa_hash_table_remove(table, entry);
   return data;
}

/* contexts */

struct work {
   struct work *next;
   struct wk_msg msg;
   struct resource *res; /* for WK_CTX_ATTACH, one reference */
   char payload[];
};

struct context {
   uint32_t id;
   pthread_mutex_t lock;
   pthread_cond_t cond;
   struct work *head, **tail;
};

static void
blob_create(struct vkr_context *vkr, struct work *work)
{
   struct wk_blob_created reply = { .err = -12 /* ENOMEM */, .pool_offset = WK_NO_OFFSET };
   struct wk_blob_create req;
   memcpy(&req, work->payload, sizeof(req));
   const size_t cmd_size = work->msg.len - sizeof(req);

   struct resource *res = calloc(1, sizeof(*res));
   if (res && vkr &&
       (!cmd_size ||
        vkr_context_submit_cmd(vkr, work->payload + sizeof(req), cmd_size)) &&
       vkr_context_create_resource(vkr, req.res, req.blob_id, req.size, req.flags,
                                   &res->blob)) {
      res->refs = 1;
      res->size = req.size;
      if (res->blob.block)
         reply.pool_offset = res->blob.block->offset;
      reply.err = 0;
      pthread_mutex_lock(&resources_lock);
      table_insert(resources, req.res, res);
      pthread_mutex_unlock(&resources_lock);
   } else {
      free(res);
   }

   send_msg((struct wk_msg){ .type = WK_BLOB_CREATED, .len = sizeof(reply),
                             .ctx = work->msg.ctx, .seq = work->msg.seq },
            &reply);
}

/* A busy Mac must not slow the guest's rendering down. macOS starts each thread at the default
 * priority, and raises it only in a process with a role. */
static void
raise_thread(void)
{
#ifdef __APPLE__
   pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
#endif
}

static void *
context_thread(void *arg)
{
   raise_thread();
   struct context *ctx = arg;
   struct vkr_context *vkr = NULL;

   for (bool running = true; running;) {
      pthread_mutex_lock(&ctx->lock);
      while (!ctx->head)
         pthread_cond_wait(&ctx->cond, &ctx->lock);
      struct work *work = ctx->head;
      ctx->head = work->next;
      if (!ctx->head)
         ctx->tail = &ctx->head;
      pthread_mutex_unlock(&ctx->lock);

      const struct wk_msg *msg = &work->msg;
      uint32_t res_id = 0;
      if (msg->len >= sizeof(res_id))
         memcpy(&res_id, work->payload, sizeof(res_id));

      switch (msg->type) {
      case WK_CTX_CREATE:
         vkr = vkr_context_create(ctx->id, retire_fence, msg->len, work->payload);
         if (!vkr)
            fprintf(stderr, "context %u: creation failed\n", ctx->id);
         break;
      case WK_CTX_DESTROY:
         running = false;
         break;
      case WK_SUBMIT:
         if (msg->len && vkr)
            vkr_context_submit_cmd(vkr, work->payload, msg->len);
         /* a broken context must not leave the guest waiting */
         if (msg->seq && (!vkr || vkr_context_get_fatal(vkr) ||
                          !vkr_context_submit_fence(vkr, VIRGL_RENDERER_FENCE_FLAG_MERGEABLE,
                                                    msg->ring, msg->seq)))
            retire_fence(ctx->id, msg->ring, msg->seq);
         break;
      case WK_BLOB_CREATE:
         blob_create(vkr, work);
         break;
      case WK_CTX_ATTACH:
         /* the context that created the resource has it already */
         if (vkr && work->res && !vkr_context_get_resource(vkr, res_id) &&
             !vkr_context_import_blob(vkr, res_id, &work->res->blob, work->res->size))
            fprintf(stderr, "context %u: cannot attach resource %u\n", ctx->id, res_id);
         break;
      case WK_CTX_DETACH:
         if (vkr)
            vkr_context_destroy_resource(vkr, res_id);
         break;
      }
      resource_unref(work->res);
      free(work);
   }

   if (vkr)
      vkr_context_destroy(vkr);
   pthread_cond_destroy(&ctx->cond);
   pthread_mutex_destroy(&ctx->lock);
   free(ctx);
   return NULL;
}

static struct context *
context_start(uint32_t id)
{
   struct context *ctx = calloc(1, sizeof(*ctx));
   if (!ctx)
      quit(1, "out of memory");
   ctx->id = id;
   ctx->tail = &ctx->head;
   pthread_mutex_init(&ctx->lock, NULL);
   pthread_cond_init(&ctx->cond, NULL);
   pthread_t thread;
   if (pthread_create(&thread, NULL, context_thread, ctx))
      quit(1, "cannot start a thread");
   pthread_detach(thread);
   table_insert(contexts, id, ctx);
   return ctx;
}

static void
handle_msg(struct work *work)
{
   const struct wk_msg *msg = &work->msg;
   uint32_t res_id = 0;

   const size_t min_len = msg->type == WK_BLOB_CREATE ? sizeof(struct wk_blob_create)
                          : msg->type == WK_CTX_ATTACH || msg->type == WK_CTX_DETACH ||
                                msg->type == WK_RES_UNREF
                             ? sizeof(res_id)
                             : 0;
   if (msg->len < min_len)
      quit(1, "short message");
   if (msg->len >= sizeof(res_id))
      memcpy(&res_id, work->payload, sizeof(res_id));

   if (msg->type == WK_RES_UNREF) {
      pthread_mutex_lock(&resources_lock);
      struct resource *res = table_find(resources, res_id, true);
      pthread_mutex_unlock(&resources_lock);
      resource_unref(res);
      free(work);
      return;
   }

   struct context *ctx = msg->type == WK_CTX_CREATE
                            ? context_start(msg->ctx)
                            : table_find(contexts, msg->ctx, msg->type == WK_CTX_DESTROY);
   if (!ctx)
      quit(1, "message for an unknown context");

   /* Look the resource up here: a WK_RES_UNREF may follow before the thread runs. */
   if (msg->type == WK_CTX_ATTACH) {
      pthread_mutex_lock(&resources_lock);
      work->res = table_find(resources, res_id, false);
      if (work->res)
         atomic_fetch_add(&work->res->refs, 1);
      pthread_mutex_unlock(&resources_lock);
   }

   pthread_mutex_lock(&ctx->lock);
   *ctx->tail = work;
   ctx->tail = &work->next;
   /* wake under the lock: the thread frees ctx after WK_CTX_DESTROY */
   pthread_cond_signal(&ctx->cond);
   pthread_mutex_unlock(&ctx->lock);
}

#ifdef __APPLE__
/* Tells the viewer which IOSurface is behind the resource that the VM's display shows: each
 * connection sends one resource id and gets one id for IOSurfaceLookup(), or 0.
 */
static void *
surface_thread(void *arg)
{
   const int server = (int)(intptr_t)arg;
   for (;;) {
      const int client = accept(server, NULL, NULL);
      if (client < 0) {
         if (errno == EINTR || errno == ECONNABORTED)
            continue;
         quit(1, "cannot accept on " SURFACE_SOCK_PATH);
      }
      setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &(struct timeval){ .tv_sec = 1 },
                 sizeof(struct timeval));
      uint32_t id;
      if (recv(client, &id, sizeof(id), MSG_WAITALL) == sizeof(id)) {
         pthread_mutex_lock(&resources_lock);
         struct resource *res = table_find(resources, id, false);
         id = res && res->blob.type == VIRGL_RESOURCE_FD_OPAQUE
                 ? wk_surface_id(res->blob.shared)
                 : 0;
         pthread_mutex_unlock(&resources_lock);
         send(client, &id, sizeof(id), 0);
      }
      close(client);
   }
}

static void
serve_surfaces(void)
{
   const struct sockaddr_un addr = { .sun_family = AF_UNIX, .sun_path = SURFACE_SOCK_PATH };
   const int server = socket(AF_UNIX, SOCK_STREAM, 0);
   unlink(SURFACE_SOCK_PATH);
   pthread_t thread;
   if (server < 0 || bind(server, (const struct sockaddr *)&addr, sizeof(addr)) ||
       chmod(SURFACE_SOCK_PATH, 0600) || listen(server, 8) ||
       pthread_create(&thread, NULL, surface_thread, (void *)(intptr_t)server))
      quit(1, "cannot listen on " SURFACE_SOCK_PATH);
   pthread_detach(thread);
}
#endif

/* Until wulkand listens, libkrun closes the connection at once. */
static void
connect_to_vm(struct wk_msg *msg, struct wk_hello *hello)
{
   struct sockaddr_un addr = { .sun_family = AF_UNIX, .sun_path = SOCK_PATH };
   for (bool first = true;; first = false) {
      sock = socket(AF_UNIX, SOCK_STREAM, 0);
      if (sock < 0)
         quit(1, "cannot create a socket");
      if (!connect(sock, (struct sockaddr *)&addr, sizeof(addr)) &&
          recv_all(msg, sizeof(*msg)) && recv_all(hello, sizeof(*hello)))
         return;
      if (first)
         fprintf(stderr, "wulkan-host: waiting for wulkand on %s\n", SOCK_PATH);
      close(sock);
      usleep(500000);
   }
}

/* The pool is in a directory the guest can write to: it must not lead us to another file. */
static void *
map_pool(const char *dir, const char *name, uint64_t size)
{
   if (strchr(name, '/'))
      quit(1, "the pool's name is a path");
   if (snprintf(pool_path, sizeof(pool_path), "%s/%s", dir, name) >= (int)sizeof(pool_path))
      quit(1, "pool path too long");

   int fd = open(pool_path, O_RDWR | O_NOFOLLOW | O_CLOEXEC);
   struct stat st;
   if (fd < 0 || fstat(fd, &st) || !S_ISREG(st.st_mode) || st.st_nlink != 1 || !size ||
       (uint64_t)st.st_size < size) {
      pool_path[0] = 0;
      quit(1, "cannot open the pool file");
   }
#ifdef __APPLE__
   /* macOS would write the file to the disk. The VM maps this memory instead of it, see
    * patches/libkrun-macos-shared-memory.patch. */
   close(fd);
   snprintf(pool_shm, sizeof(pool_shm), "/wulkan-%llu", (unsigned long long)st.st_ino);
   fd = shm_open(pool_shm, O_RDWR | O_CREAT | O_EXCL, 0600);
   if (fd < 0 || ftruncate(fd, size))
      quit(1, "cannot create the pool's memory");
#endif
   void *base = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
   close(fd);
   if (base == MAP_FAILED)
      quit(1, "cannot map the pool");
   return base;
}

static void *
log_pool_usage(UNUSED void *arg)
{
   for (;;) {
      sleep(10);
      uint64_t used, high_water;
      wk_pool_usage(&used, &high_water);
      fprintf(stderr, "wulkan-host: pool: %llu MiB in use, %llu MiB ever used\n",
              (unsigned long long)used >> 20, (unsigned long long)high_water >> 20);
   }
   return NULL;
}

int
main(int argc, char **argv)
{
   setvbuf(stderr, NULL, _IONBF, 0);
   if (argc != 2) {
      fprintf(stderr, "usage: wulkan-host POOL_DIR\n");
      return 2;
   }
   signal(SIGPIPE, SIG_IGN);

#ifdef __APPLE__
   task_category_policy_data_t role = { .role = TASK_DEFAULT_APPLICATION };
   task_policy_set(mach_task_self(), TASK_CATEGORY_POLICY, (task_policy_t)&role,
                   TASK_CATEGORY_POLICY_COUNT);
#endif
   raise_thread();

   static const struct vkr_renderer_callbacks callbacks = { log_line, retire_fence };
   if (!vkr_renderer_init(VKR_RENDERER_THREAD_SYNC | VKR_RENDERER_ASYNC_FENCE_CB, &callbacks))
      quit(1, "vkr_renderer_init failed");
   resources = _mesa_hash_table_create(NULL, _mesa_hash_pointer, _mesa_key_pointer_equal);
   contexts = _mesa_hash_table_create(NULL, _mesa_hash_pointer, _mesa_key_pointer_equal);

   struct wk_msg msg;
   struct wk_hello hello;
   connect_to_vm(&msg, &hello);
   if (msg.type != WK_HELLO || msg.len != sizeof(hello) || hello.version != WK_PROTO_VERSION)
      quit(1, "bad hello");
   hello.section[sizeof(hello.section) - 1] = 0;
   wk_pool_init(map_pool(argv[1], hello.section, hello.pool_size), hello.pool_size);

#ifdef __APPLE__
   serve_surfaces();
#endif

   struct virgl_renderer_capset_venus capset;
   vkr_get_capset(&capset, 0);
   send_msg((struct wk_msg){ .type = WK_CAPSET, .len = sizeof(capset) }, &capset);
   fprintf(stderr, "wulkan-host: connected, pool of %llu MiB\n",
           (unsigned long long)hello.pool_size >> 20);
   pthread_t thread;
   if (!pthread_create(&thread, NULL, log_pool_usage, NULL))
      pthread_detach(thread);

   while (recv_all(&msg, sizeof(msg))) {
      struct work *work = malloc(sizeof(*work) + msg.len);
      if (!work)
         quit(1, "out of memory");
      work->next = NULL;
      work->msg = msg;
      work->res = NULL;
      if (!recv_all(work->payload, msg.len))
         break;
      handle_msg(work);
   }
   quit(0, "connection closed");
}
