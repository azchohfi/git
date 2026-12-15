#define USE_THE_REPOSITORY_VARIABLE

#include "test-tool.h"
#include "git-compat-util.h"
#include "attr.h"
#include "environment.h"
#include "odb.h"
#include "read-cache-ll.h"
#include "repository.h"
#include "setup.h"
#include "strbuf.h"
#include "string-list.h"
#include "thread-utils.h"

/*
 * test-tool attr-threads [--shared] [--checkout] [--threads=<n>]
 *                        [--rounds=<n>] <attr>... < paths
 *
 * Looks up <attr> for every path read from stdin, first in one thread to
 * get the expected values, then from <n> threads at once, each going
 * through all the paths <rounds> times in its own shuffled order.
 * Prints the number of lookups whose result differed from the expected
 * one. Each thread has its own "struct attr_check". --shared makes them
 * share one instead (as convert_attrs() does), which is not supported
 * and only useful to see what goes wrong. With
 * --checkout, attributes are read in GIT_ATTR_CHECKOUT direction, i.e.
 * from the index, which involves the object store.
 */

struct shared {
	struct string_list *paths;
	const char **expected;
	const char **attrs;
	int nr_attrs;
	int rounds;
	struct attr_check *shared_check;
	char **cold;	/* --cold: first answer per path, to compare afterwards */
	int mismatches;
	pthread_mutex_t mutex;
	/* start barrier, so that the threads really start at the same time */
	pthread_cond_t start;
	int waiting, nr_threads;
};

static void wait_for_all_threads(struct shared *s)
{
	pthread_mutex_lock(&s->mutex);
	if (++s->waiting == s->nr_threads)
		pthread_cond_broadcast(&s->start);
	else
		while (s->waiting < s->nr_threads)
			pthread_cond_wait(&s->start, &s->mutex);
	pthread_mutex_unlock(&s->mutex);
}

struct worker {
	struct shared *s;
	unsigned int seed;
	pthread_t thread;
};

static char *format_result(struct attr_check *check)
{
	struct strbuf sb = STRBUF_INIT;
	int i;

	for (i = 0; i < check->nr; i++) {
		const char *v = check->items[i].value;
		if (i)
			strbuf_addch(&sb, ' ');
		strbuf_addstr(&sb, ATTR_TRUE(v) ? "set" :
				   ATTR_FALSE(v) ? "unset" :
				   ATTR_UNSET(v) ? "unspecified" : v);
	}
	return strbuf_detach(&sb, NULL);
}

static struct attr_check *new_check(struct shared *s)
{
	struct attr_check *check = attr_check_alloc();
	int i;

	for (i = 0; i < s->nr_attrs; i++)
		attr_check_append(check, git_attr(s->attrs[i]));
	return check;
}

static void *run(void *data)
{
	struct worker *w = data;
	struct shared *s = w->s;
	struct attr_check *check = s->shared_check ? s->shared_check : new_check(s);
	size_t nr = s->paths->nr, *order, i;
	int r, mismatches = 0;

	ALLOC_ARRAY(order, nr);
	for (i = 0; i < nr; i++)
		order[i] = i;

	wait_for_all_threads(s);

	for (r = 0; r < s->rounds; r++) {
		for (i = nr - 1; i > 0; i--) {
			size_t j, tmp;
			w->seed = w->seed * 1103515245 + 12345;
			j = (w->seed >> 8) % (i + 1);
			tmp = order[i];
			order[i] = order[j];
			order[j] = tmp;
		}
		for (i = 0; i < nr; i++) {
			size_t k = order[i];
			char *got;

			git_check_attr(the_repository->index,
				       s->paths->items[k].string, check);
			got = format_result(check);
			if (!s->expected) {
				/* cold start: remember, compare later */
				pthread_mutex_lock(&s->mutex);
				if (!s->cold[k])
					s->cold[k] = got;
				else if (strcmp(got, s->cold[k]))
					mismatches++;
				pthread_mutex_unlock(&s->mutex);
				if (s->cold[k] != got)
					free(got);
				continue;
			}
			if (strcmp(got, s->expected[k]))
				mismatches++;
			free(got);
		}
	}

	free(order);
	if (!s->shared_check)
		attr_check_free(check);

	pthread_mutex_lock(&s->mutex);
	s->mismatches += mismatches;
	pthread_mutex_unlock(&s->mutex);
	return NULL;
}

int cmd__attr_threads(int argc, const char **argv)
{
	struct string_list paths = STRING_LIST_INIT_DUP;
	struct strbuf line = STRBUF_INIT;
	struct shared s = { .paths = &paths, .rounds = 3 };
	struct attr_check *check;
	struct worker *workers;
	int nr_threads = 8, shared = 0, checkout = 0, cold = 0, prepare = 0, i;
	size_t k;

	setup_git_directory(the_repository);

	for (argc--, argv++; argc && starts_with(*argv, "--"); argc--, argv++) {
		if (!strcmp(*argv, "--shared"))
			shared = 1;
		else if (!strcmp(*argv, "--checkout"))
			checkout = 1;
		else if (!strcmp(*argv, "--cold"))
			cold = 1;
		else if (!strcmp(*argv, "--prepare"))
			prepare = 1;
		else if (skip_prefix(*argv, "--threads=", argv))
			nr_threads = atoi(*argv);
		else if (skip_prefix(*argv, "--rounds=", argv))
			s.rounds = atoi(*argv);
		else
			die("unknown option '%s'", *argv);
	}
	if (!argc)
		die("usage: test-tool attr-threads [<options>] <attr>... < paths");
	s.attrs = argv;
	s.nr_attrs = argc;

	if (repo_read_index(the_repository) < 0)
		die("could not read index");
	if (checkout)
		git_attr_set_direction(GIT_ATTR_CHECKOUT);

	while (strbuf_getline(&line, stdin) != EOF)
		string_list_append(&paths, line.buf);

	/*
	 * Expected values, from a single thread. With --cold, the threads
	 * go first, so that they also race on any lazy initialization, and
	 * the expected values are computed after they are done.
	 */
	check = new_check(&s);
	if (cold) {
		CALLOC_ARRAY(s.cold, paths.nr);
	} else {
		ALLOC_ARRAY(s.expected, paths.nr);
		for (k = 0; k < paths.nr; k++) {
			git_check_attr(the_repository->index, paths.items[k].string, check);
			s.expected[k] = format_result(check);
		}
	}
	if (shared)
		s.shared_check = check;

	if (checkout)
		enable_obj_read_lock();
	if (prepare)
		git_attr_prepare_threads();
	pthread_mutex_init(&s.mutex, NULL);
	pthread_cond_init(&s.start, NULL);
	s.nr_threads = nr_threads;
	CALLOC_ARRAY(workers, nr_threads);
	for (i = 0; i < nr_threads; i++) {
		workers[i].s = &s;
		workers[i].seed = 4711 + i;
		if (pthread_create(&workers[i].thread, NULL, run, &workers[i]))
			die("could not start thread");
	}
	for (i = 0; i < nr_threads; i++)
		pthread_join(workers[i].thread, NULL);
	if (checkout)
		disable_obj_read_lock();

	if (cold) {
		for (k = 0; k < paths.nr; k++) {
			char *want;
			git_check_attr(the_repository->index, paths.items[k].string, check);
			want = format_result(check);
			if (!s.cold[k] || strcmp(want, s.cold[k]))
				s.mismatches++;
			free(want);
			free(s.cold[k]);
		}
		free(s.cold);
	}

	printf("paths %"PRIuMAX" threads %d lookups %"PRIuMAX" mismatches %d\n",
	       (uintmax_t)paths.nr, nr_threads,
	       (uintmax_t)paths.nr * s.rounds * nr_threads, s.mismatches);

	for (k = 0; s.expected && k < paths.nr; k++)
		free((char *)s.expected[k]);
	free(s.expected);
	free(workers);
	attr_check_free(check);
	string_list_clear(&paths, 0);
	strbuf_release(&line);
	return !!s.mismatches;
}
