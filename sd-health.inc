/* TG4040 StockOS. No user-supplied device paths. All media access is read only.
 * The opener and parser are separate so test fixtures never touch block devices. */
#include <stdint.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <sys/klog.h>
#include <time.h>


enum CardStatus {
    CARD_UNKNOWN, CARD_CLEAR, CARD_UNCLEAN, CARD_IO, CARD_RO, CARD_BUSY,
    CARD_LAYOUT, CARD_MISMATCH, CARD_INVALID, CARD_STOPPED, CARD_FAT_FLAG
};
typedef struct {
    enum CardStatus status;
    bool deep, fat32, mounted, ro, log_ok, unclean, io, hard, flag, mirrored, checked;
    uint64_t total;
    Uint32 elapsed;
    unsigned kernel_peak;
} CardResult;
typedef struct {
    SDL_atomic_t done, cancel;
    CardResult result;
} CardJob;

static uint32_t sd16(const unsigned char *p){return (uint32_t)p[0]+((uint32_t)p[1]<<8);}
static uint32_t sd32(const unsigned char *p){return sd16(p)+(sd16(p+2)<<16);}
static bool sd_bytes(int fd,uint64_t offset,unsigned char *buf,size_t n)
{
    return pread(fd,buf,n,(off_t)offset)==(ssize_t)n;
}
static void sd_log_line(CardResult *r,const char *s)
{
    if(!strstr(s,"mmcblk1p1:") && !strstr(s,"(mmcblk1p1)") &&
       !strstr(s,"dev mmcblk1,") && !strstr(s,"dev mmcblk1p1,") &&
       !strstr(s,"mmcblk1:") && !strstr(s,"mmcblk1p1)"))return;
    if(strstr(s,"not properly unmounted") || strstr(s,"not cleanly unmounted"))
        r->unclean=true;
    else if(strstr(s,"I/O error") || strstr(s,"Filesystem has been set read-only") ||
            strstr(s,"FAT read failed") || strstr(s,"error reading") ||
            strstr(s,"invalid cluster") || strstr(s,"FAT-fs error") || strstr(s,"(mmcblk1p1): error") ||
            strstr(s,"error -110") || strstr(s,"error -84"))r->io=true;
}
/* Share the bounded READ_ALL snapshot with SD diagnostics. The count covers
 * timestamped kernel lines, including messages filtered out of the console. */
static void inspect_kernel_sample(CardResult *r, char *buf, long now)
{
    long second=-1;
    unsigned lines=0;
    char *ctx=NULL;
    for(char *s=strtok_r(buf,"\n",&ctx);s;s=strtok_r(NULL,"\n",&ctx)){
        sd_log_line(r,s);
        const char *p=s;
        if(*p=='<'){
            p=strchr(p,'>');
            if(!p)continue;
            p++;
        }
        if(*p!='[' || now<0)continue;
        char *end;
        long t=strtol(p+1,&end,10);
        if(end==p+1 || *end!='.' || t<0 || t>now || now-t>=10)continue;
        char *fraction=end+1;
        end=fraction+strspn(fraction,"0123456789");
        if(end==fraction || *end!=']')continue;
        if(t!=second){second=t;lines=0;}
        if(++lines>r->kernel_peak)r->kernel_peak=lines;
    }
}
static void sd_logs(CardResult *r)
{
    /* SYSLOG_ACTION_READ_ALL never clears or consumes the kernel ring. */
    const int cap=256*1024;
    char *buf=malloc(cap+1);
    if(buf){
        int n=klogctl(3,buf,cap);
        if(n>0){
            r->log_ok=true;buf[n]=0;
            struct timespec now;
            inspect_kernel_sample(r,buf,clock_gettime(CLOCK_MONOTONIC,&now)==0?now.tv_sec:-1);
        }
        free(buf);
    }
    /* Use only the matching observed boot, never an earlier panic or incident. */
    FILE *f=fopen("/proc/sys/kernel/random/boot_id","r");
    char id[48]="",line[512];
    if(f){if(fscanf(f,"%36[0-9a-f-]",id)!=1)id[0]=0;fclose(f);}
    if(strlen(id)!=36)return;
    f=fopen("reboot-logs/last-transition.txt","r");
    if(!f)return;
    bool match=false,hints=false;
    for(int i=0;i<48 && fgets(line,sizeof(line),f);i++){
        if(!strncmp(line,"Boot ID: ",9))match=!strncmp(line+9,id,36) && line[45]=='\n';
        if(!strncmp(line,"Current boot hints ",19)){hints=true;continue;}
        if(hints && line[0]!='[')break;
        if(match && hints)sd_log_line(r,line);
    }
    fclose(f);
}
static bool sd_mount(CardResult *r,unsigned *id)
{
    FILE *f=fopen("/proc/self/mountinfo","r");
    if(!f)return false;
    char s[2048],opt[100],fs[32],src[80],super[128];
    int hits=0;bool ok=false;
    while(fgets(s,sizeof(s),f)){
        unsigned n,maj,min;
        char dir[96],mnt[96];
        if(sscanf(s,"%u %*u %u:%u %95s %95s %99s",&n,&maj,&min,dir,mnt,opt)!=6 ||
           strcmp(mnt,"/mnt/SDCARD"))continue;
        hits++;
        char *sep=strstr(s," - ");
        if(!sep || sscanf(sep+3,"%31s %79s %127s",fs,src,super)!=3 ||
           strcmp(dir,"/") || strcmp(fs,"vfat") || strcmp(src,"/dev/mmcblk1p1") ||
           maj!=179 || min!=33)continue;
        r->ro=!strncmp(opt,"ro,",3)||!strncmp(super,"ro,",3);
        if(!r->ro && (strncmp(opt,"rw,",3)||strncmp(super,"rw,",3)))continue;
        *id=n;ok=true;
    }
    if(ferror(f))ok=false;
    fclose(f);
    return hits==1 && ok;
}
static bool sd_idle_sample(unsigned long long *writes)
{
    FILE *f=fopen("/sys/class/block/mmcblk1/stat","r");
    if(!f)return false;
    unsigned pending=0;
    bool valid=fscanf(f,"%*s %*s %*s %*s %llu %*s %*s %*s %u",writes,&pending)==2;
    fclose(f);return valid && !pending;
}
/* Kernel read-ahead can outlive pread. Wait at most 80 ms for the queue
 * to drain. Compare write counters across the entire observation. */
static bool sd_writes(unsigned long long *writes)
{
    for(int i=0;i<5;i++){
        if(sd_idle_sample(writes))return true;
        if(i<4)SDL_Delay(20);
    }
    return false;
}
static enum CardStatus sd_check_fat(CardJob *job,int fd,uint64_t capacity,Uint32 begin)
{
    CardResult *r=&job->result;
    unsigned char b[512];
    if(!sd_bytes(fd,0,b,sizeof(b)))return CARD_IO;
    uint32_t size=sd16(b+11),spc=b[13],reserved=sd16(b+14),nf=b[16],count=sd32(b+32);
    uint32_t length=sd32(b+36),ext=sd16(b+40),root=sd32(b+44);
    uint64_t first_data=reserved+(uint64_t)nf*length;
    if(sd16(b+510)!=0xaa55 || (size!=512 && size!=1024 && size!=2048 && size!=4096) ||
       !spc || spc>128 || (spc&(spc-1)) || !reserved || (nf!=1 && nf!=2) ||
       sd16(b+17) || sd16(b+19) || sd16(b+22) || sd16(b+42) || !length ||
       first_data>=count || (uint64_t)count*size>capacity)return CARD_LAYOUT;
    uint32_t entries=(uint32_t)((count-first_data)/spc)+2;
    if(entries<65527 || entries>0x0ffffff0u || root<2 || root>=entries ||
       (uint64_t)entries*4>(uint64_t)length*size)return CARD_LAYOUT;
    unsigned active=(ext&128)?ext&15:0;
    if(active>=nf)return CARD_LAYOUT;
    r->fat32=true;r->mirrored=nf==2 && !(ext&128);
    uint64_t start=(reserved+(uint64_t)active*length)*size;
    uint64_t stride=(uint64_t)length*size;
    /* FAT[1] is distinct from Linux's runtime dirty flag in BPB byte 65.
       Neither a live flag nor a missing log proves the last shutdown outcome. */
    uint32_t prior=0;
    for(int i=0;i<=(int)r->mirrored;i++){
        if(!sd_bytes(fd,start+i*stride,b,8))return CARD_IO;
        uint32_t v=sd32(b+4)&0x0fffffff;
        if((v&0x03ffffff)!=0x03ffffff)return CARD_LAYOUT;
        if(!(v&0x04000000))r->hard=true;
        if(!(v&0x08000000))r->flag=true;
        if(i && prior!=v)return CARD_MISMATCH;
        prior=v;
    }
    if(r->hard || r->io)return CARD_IO;
    if(r->ro)return CARD_RO;
    if(r->deep){
        /* Read only the allocation table(s), max 64 MiB total, 128 KiB RAM.
           No file contents, no attempt to reconcile or fix chains online. */
        const unsigned chunk=65536;
        uint64_t bytes=(uint64_t)entries*4;
        if(bytes*(1u+r->mirrored)>64u*1024*1024)return CARD_LAYOUT;
        unsigned char *buf=malloc(2*chunk);
        if(!buf)return CARD_UNKNOWN;
        enum CardStatus rc=CARD_CLEAR;
        for(uint64_t off=0;off<bytes;off+=chunk){
            if(SDL_AtomicGet(&job->cancel) || SDL_GetTicks()-begin>12000){rc=CARD_STOPPED;break;}
            size_t len=bytes-off<chunk?(size_t)(bytes-off):chunk;
            if(!sd_bytes(fd,start+off,buf,len) ||
               (r->mirrored && !sd_bytes(fd,start+stride+off,buf+chunk,len))){rc=CARD_IO;break;}
            for(unsigned j=0;j<len;j+=4){
                uint32_t v=sd32(buf+j)&0xfffffff;
                if(r->mirrored && (sd32(buf+chunk+j)&0xfffffff)!=v){rc=CARD_MISMATCH;break;}
                if(off+j<8)continue;
                if(v==1 || (v>=entries && v<0xffffff8) || ((off+j)/4==root && v==0)){
                    rc=CARD_INVALID;break;
                }
            }
            if(rc!=CARD_CLEAR)break;
        }
        free(buf);
        if(rc!=CARD_CLEAR)return rc;
        r->checked=true;
    }
    return r->flag?CARD_FAT_FLAG:r->unclean?CARD_UNCLEAN:r->log_ok?CARD_CLEAR:CARD_UNKNOWN;
}
static enum CardStatus sd_probe(CardJob *job,Uint32 begin)
{
    CardResult *r=&job->result;
    unsigned mount=0,after=0;
    sd_logs(r);
    if(!sd_mount(r,&mount))return CARD_UNKNOWN;
    r->mounted=true;
    if(r->io)return CARD_IO;
    if(r->ro)return CARD_RO;
    unsigned long long writes=0,end=0,sectors=0;
    if(!sd_writes(&writes))return CARD_BUSY;
    FILE *f=fopen("/sys/class/block/mmcblk1p1/size","r");
    if(!f)return CARD_UNKNOWN;
    int parsed=fscanf(f,"%llu",&sectors);fclose(f);
    if(parsed!=1 || !sectors || sectors>UINT64_MAX/512)return CARD_UNKNOWN;
    int fd=open("/dev/mmcblk1p1",O_RDONLY|O_CLOEXEC|O_NOFOLLOW);
    if(fd<0)return CARD_UNKNOWN;
    struct stat st;
    enum CardStatus status=CARD_UNKNOWN;
    if(fstat(fd,&st)==0 && S_ISBLK(st.st_mode) && major(st.st_rdev)==179 && minor(st.st_rdev)==33)
        status=sd_check_fat(job,fd,sectors*512,begin);
    close(fd);
    if(status==CARD_STOPPED || status==CARD_IO)return status;
    CardResult check={0};
    if(!sd_mount(&check,&after) || after!=mount || check.ro!=r->ro)return CARD_UNKNOWN;
    if(!sd_writes(&end) || end!=writes){r->checked=false;return CARD_BUSY;}
    r->total=sectors*512;
    return status;
}
static int sd_worker(void *arg)
{
    CardJob *job=arg;
    Uint32 begin=SDL_GetTicks();
    job->result.status=sd_probe(job,begin);
    job->result.elapsed=SDL_GetTicks()-begin;
    SDL_AtomicSet(&job->done,1);
    return 0;
}
