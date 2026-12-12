#define _POSIX_C_SOURCE 200809L
#include <SDL.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "../sd-health.inc"
#define CHECK(x) do{if(!(x)){printf("FAIL %d\n",__LINE__);return 1;}}while(0)
static void put(unsigned char *p,uint32_t x){for(int i=0;i<4;i++)p[i]=(x>>(i*8))&255;}
static int test(int fd,int deep,int cancel){
    CardJob j={0};j.result.deep=deep;j.result.log_ok=true;
    SDL_AtomicSet(&j.cancel,cancel);
    return sd_check_fat(&j,fd,70000*512,SDL_GetTicks());
}
int main(void){
    int fd=open("/tmp/pc-card.fixture",O_CREAT|O_EXCL|O_RDWR,0600);
    CHECK(fd>=0);
    unsigned char b[512]={0},a[12]={0};
    b[12]=2;b[13]=1;b[14]=32;b[16]=2;put(b+32,70000);put(b+36,550);b[44]=2;b[65]=1;
    b[510]=85;b[511]=170;
    put(a,0xffffff8);put(a+4,0xfffffff);put(a+8,0xfffffff);
    unsigned f1=32*512,f2=(32+550)*512;
    CHECK(ftruncate(fd,70000*512)==0 && pwrite(fd,b,512,0)==512);
    CHECK(pwrite(fd,a,12,f1)==12 && pwrite(fd,a,12,f2)==12);
    CHECK(test(fd,0,0)==CARD_CLEAR && test(fd,1,0)==CARD_CLEAR);
    puts("PASS Mounted FAT32 runtime dirty byte alone is not evidence of damage");
    CHECK(test(fd,1,1)==CARD_STOPPED);
    puts("PASS Cancel bounded table scan");
    put(a+4,0x7ffffff);CHECK(pwrite(fd,a,12,f1)==12);
    CHECK(test(fd,0,0)==CARD_MISMATCH);
    CHECK(pwrite(fd,a,12,f2)==12 && test(fd,0,0)==CARD_FAT_FLAG);
    puts("PASS Mirror disagreement and FAT[1] flag distinguished");
    put(a+4,0xbffffff);CHECK(pwrite(fd,a,12,f1)==12 && pwrite(fd,a,12,f2)==12);
    CHECK(test(fd,0,0)==CARD_IO);
    puts("PASS FAT hard error flag");
    put(a+4,0xfffffff);put(a+8,70001);
    CHECK(pwrite(fd,a,12,f1)==12 && pwrite(fd,a,12,f2)==12);
    CHECK(test(fd,1,0)==CARD_INVALID);
    puts("PASS Out of range cluster");
    put(a+8,0xfffffff);CHECK(pwrite(fd,a,12,f2)==12 && test(fd,1,0)==CARD_MISMATCH);
    b[40]=129;CHECK(pwrite(fd,b,512,0)==512 && test(fd,1,0)==CARD_CLEAR);
    puts("PASS Inactive FAT ignored only when explicitly selected");
    b[40]=130;CHECK(pwrite(fd,b,512,0)==512 && test(fd,0,0)==CARD_LAYOUT);
    b[40]=0;put(b+32,70001);CHECK(pwrite(fd,b,512,0)==512 && test(fd,0,0)==CARD_LAYOUT);
    CHECK(ftruncate(fd,16)==0 && test(fd,0,0)==CARD_IO);close(fd);
    puts("PASS Invalid BPB, invalid FAT selection and truncated read");
    CardResult r={0};
    sd_log_line(&r,"FAT-fs (mmcblk0p1): not properly unmounted");
    sd_log_line(&r,"FAT-fs (mmcblk1p1): utf8 is not a recommended IO charset");
    CHECK(!r.unclean&&!r.io);
    sd_log_line(&r,"FAT-fs (mmcblk1p1): Volume was not properly unmounted.");
    CHECK(r.unclean&&!r.io);
    sd_log_line(&r,"blk_update_request: I/O error, dev mmcblk1, sector 2");
    CHECK(r.io);
    puts("PASS Matching card only, unclean mount and I/O evidence");
    CardResult recent={0};
    char sample[8192]={0};
    for(int i=0;i<100;i++)strcat(sample,"<3>[   12.30000] test\n");
    strcat(sample,"[ 13.000] test\n[ 13.1] test\n[  12.xyz] bad\n");
    char copy[8192];
    strcpy(copy,sample);
    inspect_kernel_sample(&recent,sample,21);
    CHECK(recent.kernel_peak==100);
    recent.kernel_peak=0;
    inspect_kernel_sample(&recent,copy,22);
    CHECK(recent.kernel_peak==2);
    puts("PASS One-second burst counted once, expired samples ignored");
    CardJob absent={0};CHECK(!sd_worker(&absent) && absent.result.status==CARD_UNKNOWN);
    puts("PASS No supported mount never gives a clean result");
    return 0;
}