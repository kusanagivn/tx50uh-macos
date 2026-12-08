// Offline test of port/host/rxreorder.h. From port/: clang -O1 -fsanitize=address,undefined -Ihost -include string.h tests/rxreorder_test.c -o /tmp/rxro && /tmp/rxro
#include "rxreorder.h"
#include <stdio.h>
#include <stdlib.h>
#include <assert.h>
static int out[100000], n;
static void deliver(void *it, void *c){ out[n++] = (int)(intptr_t)it; }
static void run(unsigned seed, int total, int loss_pct, int dup_pct, int shuffle_win, int start_sn, int size)
{
	srand(seed); struct rxro r; memset(&r,0,sizeof r); rxro_start(&r, start_sn, size); n = 0;
	int *order = malloc(total*sizeof(int)); for (int i=0;i<total;i++) order[i]=i;
	for (int i=0;i<total;i++){ int j=i+rand()%shuffle_win; if(j>=total)j=total-1; int t=order[i];order[i]=order[j];order[j]=t; }
	uint64_t now=0; int sent=0, dropped_new=0;
	for (int k=0;k<total;k++){
		int idx=order[k]; now += 1;
		if (rand()%100 < loss_pct) continue;             /* lost forever */
		int sn=(start_sn+idx)&0xfff;
		for (int rep=0; rep < 1 + (rand()%100<dup_pct); rep++) {
			enum rxro_result res = rxro_in(&r, sn, (void*)(intptr_t)(idx+1), now, deliver, NULL);
			if (res==RXRO_DROP) dropped_new++; else assert(res==RXRO_TAKEN);
		}
		rxro_tick(&r, now, 100, deliver, NULL); sent++;
	}
	now += 1000; rxro_tick(&r, now, 100, deliver, NULL); rxro_stop(&r, deliver, NULL);
	for (int i=1;i<n;i++) assert(out[i] > out[i-1]);       /* strictly increasing: ordered, no duplicates */
	printf("seed %u win %d loss %d%% dup %d%% size %d: sent %d delivered %d, in order\n", seed, shuffle_win, loss_pct, dup_pct, size, sent, n);
	assert(n <= sent);
	free(order);
}
int main(void){
	run(1, 5000, 0, 0, 1, 0, 64);        /* perfect order: everything delivered */
	{ int ok = n==5000; assert(ok); }
	run(2, 5000, 0, 0, 8, 100, 64);      /* mild reordering, nothing lost: all delivered */
	{ int ok = n==5000; assert(ok); }
	run(3, 5000, 10, 10, 12, 4090, 64);  /* wraps 4095->0 */
	run(4, 20000, 25, 20, 30, 2000, 32);
	run(5, 3000, 2, 50, 3, 0, 1);
	/* timeout: hole never filled releases held frames */
	{ struct rxro r; memset(&r,0,sizeof r); rxro_start(&r,0,64); n=0;
	  rxro_in(&r,1,(void*)2,10,deliver,NULL); rxro_in(&r,2,(void*)3,11,deliver,NULL); assert(n==0);
	  rxro_tick(&r,50,100,deliver,NULL); assert(n==0);
	  rxro_tick(&r,111,100,deliver,NULL); assert(n==2 && out[0]==2 && out[1]==3); assert(r.head==3 && r.stored==0);
	  assert(rxro_in(&r,0,(void*)1,200,deliver,NULL)==RXRO_DROP); printf("timeout + late frame ok\n"); }
	/* inactive session passes through */
	{ struct rxro r; memset(&r,0,sizeof r); assert(rxro_in(&r,5,(void*)1,0,deliver,NULL)==RXRO_PASS); }
	puts("ALL OK"); return 0; }
