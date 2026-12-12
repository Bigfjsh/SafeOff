#define _POSIX_C_SOURCE 200809L
#include "reboot-ui.h"

#include <ctype.h>
#include <dirent.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "ui-font-metrics.h"
#include "sd-health.inc"

enum { RETAINED = 10, ROWS = 4, COLUMNS = 79, LINES = 16, MAX_LINES = 620 };
enum view { HOME, NOTICE, HISTORY, REPORT, POWER_CONFIRM, POWER_FINAL, EXIT_CONFIRM, POWER_PROGRESS, CLEAR_CONFIRM, SD_HEALTH };

typedef struct {
    char name[47], time[40], cause[36], confidence[16], storage[92], classification[42];
    bool read;
} Incident;

typedef struct {
    char before_live[8], before_saved[8];
    char live[8], saved[8], result[120];
    bool simulate;
    SDL_atomic_t done;
} SftpJob;

typedef struct {
    char irq[32], console[32], mode[8], ci[8], cc[8], saved_irq[8], saved_console[8];
} ProtectionSnapshot;
typedef struct {
    ProtectionSnapshot before, after;
    int action;
    bool simulate;
    char result[120];
    SDL_atomic_t done;
} ProtectionJob;

/* CP06 RC3: one finite, read-only worker, owned by the foreground UI.
 * A generation token prevents an old/canceled result from authorizing poweroff. */
typedef struct {
    char status[180];
    unsigned generation;
    Uint32 completed_at;
    bool ready, final, simulate, simulated_ready;
    SDL_atomic_t done;
} PowerJob;

struct reboot_ui {
    SDL_Renderer *r;
    SDL_Texture *font, *backdrop, *icons;
    enum view view, return_to;
    Incident incidents[RETAINED];
    int count, selected, first, lines, top, notice_choice;
    unsigned total;
    int menu_choice, confirm_choice, home_column;
    bool shutdown_requested, power_ready, simulation;
    bool exit_requested, history_boot, history_clear, power_locked;
    bool history_header_clear;
    int wake_count, sampled_wake;
    int progress_step;
    char irq_state[32], console_state[32], power_status[180];
    char irq_saved[8], console_saved[8], sftp_state[8], sftp_saved[8];
    char profile[8], custom_irq[8], custom_console[8];
    bool tab_custom;
    SDL_Thread *policy_thread;
    ProtectionJob policy_job;
    SDL_Thread *live_thread;
    SDL_Thread *card_thread;
    CardJob card_job;
    CardResult health;
    bool card_started;
    ProtectionSnapshot observed;
    SDL_atomic_t live_done;
    unsigned live_generation, sampled_generation;
    Uint32 next_sample;
    SDL_Thread *sftp_thread;
    SftpJob sftp_job;
    SDL_Thread *power_thread;
    PowerJob power_job;
    unsigned power_generation;
    Uint32 power_next_check, power_verified_at;
    bool power_known, power_final_pending, power_refresh_enabled, power_sim_ready;
    char last_boot[45], error[120];
    char (*report)[COLUMNS + 1];
};

/* Cobalt Shield: a cold-white dashboard with pre-rendered soft shadows.
 * Only dynamic state, focus and secondary pages are painted at runtime. */
static const SDL_Color bg={242,245,250,255}, card={255,255,255,255};
static const SDL_Color border={222,228,237,255}, text={23,35,62,255};
static const SDL_Color muted={100,114,138,255}, blue={36,87,229,255};
static const SDL_Color green={7,131,93,255}, gold={148,96,13,255};
static const SDL_Color red={180,35,24,255}, white={255,255,255,255};
static const SDL_Color pale_blue={233,239,255,255}, pale_green={225,245,235,255};
static const SDL_Color pale_gold={255,244,219,255}, amber={210,138,22,255};
static const SDL_Color shade={215,223,235,255}, focus_fill={242,246,255,255};
static const SDL_Color hero_sub={224,233,255,255};

static void rect(RebootUI *ui,int x,int y,int w,int h,SDL_Color c)
{
    if(w<=0 || h<=0)return;
    const SDL_Rect box={x,y,w,h};
    SDL_SetRenderDrawColor(ui->r,c.r,c.g,c.b,c.a);
    SDL_RenderFillRect(ui->r,&box);
}
static unsigned glyph(unsigned char c){return (c>=32 && c<=126?c:'?')-32;}
static int measure(const char *s,int tier)
{
    int w=0;
    while(*s)w+=font_widths[tier-1][glyph((unsigned char)*s++)];
    return w;
}
/* Render coverage masks with SDL's normal alpha blending. All glyph metrics
 * and masks are generated on PC; no font parsing or text rasterization here. */
static void label(RebootUI *ui,int x,int y,int tier,SDL_Color c,const char *s)
{
    SDL_SetTextureColorMod(ui->font,c.r,c.g,c.b);
    for(;*s && x<1000;s++){
        unsigned i=glyph((unsigned char)*s);
        int w=font_widths[tier-1][i];
        if(*s!=' '){
            SDL_Rect src={(int)(i%16)*44,((tier-1)*6+(int)(i/16))*48,44,48};
            SDL_Rect dst={x-2,y,44,48};
            SDL_RenderCopy(ui->r,ui->font,&src,&dst);
        }
        x+=w;
    }
}
static void fit(RebootUI *ui,int x,int y,int tier,SDL_Color c,const char *s,int maxw)
{
    char buf[192];
    size_t n=strlen(s);
    if(n>=sizeof(buf))n=sizeof(buf)-1;
    memcpy(buf,s,n);buf[n]=0;
    if(measure(buf,tier)>maxw || s[n]){
        int ell=measure("...",tier);
        while(n && (measure(buf,tier)+ell>maxw || n>sizeof(buf)-4))buf[--n]=0;
        if(maxw>=ell)strcpy(buf+n,"...");
    }
    label(ui,x,y,tier,c,buf);
}
static void centered(RebootUI *ui,int x,int y,int w,int tier,SDL_Color c,const char *s)
{
    int left=x+(w-measure(s,tier))/2;
    label(ui,left<x?x:left,y,tier,c,s);
}
static void roundrect(RebootUI *ui,int x,int y,int w,int h,int r,SDL_Color c)
{
    if(w<=0 || h<=0)return;
    if(r>w/2)r=w/2;
    if(r>h/2)r=h/2;
    if(r>32)r=32;
    if(r<=0){rect(ui,x,y,w,h,c);return;}
    SDL_Rect parts[65];
    int n=0;
    parts[n++]=(SDL_Rect){x,y+r,w,h-2*r};
    for(int i=0;i<r;i++){
        int d=0;
        while((d+1)*(d+1)+(r-i-1)*(r-i-1)<=r*r)d++;
        parts[n++]=(SDL_Rect){x+r-d,y+i,w-2*r+2*d,1};
        parts[n++]=(SDL_Rect){x+r-d,y+h-1-i,w-2*r+2*d,1};
    }
    SDL_SetRenderDrawColor(ui->r,c.r,c.g,c.b,c.a);
    SDL_RenderFillRects(ui->r,parts,n);
}
static int corner_inset(int r,int y)
{
    int d=0;
    while((d+1)*(d+1)+(r-y-1)*(r-y-1)<=r*r)d++;
    return r-d;
}
static void outline_round(RebootUI *ui,int x,int y,int w,int h,SDL_Color c)
{
    /* Solid three-pixel rounded focus ring in a single batched draw. */
    const int r=17,t=3;
    if(w<=2*r || h<=2*r)return;
    SDL_Rect parts[4*17+2];int n=0;
    parts[n++]=(SDL_Rect){x,y+r,t,h-2*r};
    parts[n++]=(SDL_Rect){x+w-t,y+r,t,h-2*r};
    for(int row=0;row<r;row++){
        int outer=corner_inset(r,row);
        int ys[]={y+row,y+h-1-row};
        for(int k=0;k<2;k++){
            if(row<t)parts[n++]=(SDL_Rect){x+outer,ys[k],w-2*outer,1};
            else{
                int inner=t+corner_inset(r-t,row-t);
                int z=inner-outer;
                if(z>0){
                    parts[n++]=(SDL_Rect){x+outer,ys[k],z,1};
                    parts[n++]=(SDL_Rect){x+w-inner,ys[k],z,1};
                }
            }
        }
    }
    SDL_SetRenderDrawColor(ui->r,c.r,c.g,c.b,c.a);
    SDL_RenderFillRects(ui->r,parts,n);
}
static void panel_fill(RebootUI *ui,int x,int y,int w,int h,bool selected,SDL_Color fill)
{
    /* Cheap two-tone shadow, batched rectangles. Home shadows are baked. */
    roundrect(ui,x,y+7,w,h,16,(SDL_Color){231,236,244,255});
    roundrect(ui,x+1,y+4,w-2,h,16,shade);
    roundrect(ui,x,y,w,h,16,border);
    roundrect(ui,x+1,y+1,w-2,h-2,15,fill);
    if(selected)outline_round(ui,x-2,y-2,w+4,h+4,blue);
}
static void panel(RebootUI *ui,int x,int y,int w,int h,bool selected)
{
    panel_fill(ui,x,y,w,h,selected,selected?focus_fill:card);
}
static void icon(RebootUI *ui,int id,int x,int y,int size,SDL_Color c)
{
    SDL_Rect src={id*68+2,2,64,64},dst={x,y,size,size};
    SDL_SetTextureColorMod(ui->icons,c.r,c.g,c.b);
    SDL_RenderCopy(ui->r,ui->icons,&src,&dst);
}
static void icon_tile(RebootUI *ui,int id,int x,int y,int size,SDL_Color fill,SDL_Color ink)
{
    roundrect(ui,x,y,size,size,12,fill);
    icon(ui,id,x+3,y+3,size-6,ink);
}
static SDL_Texture *load_mask(SDL_Renderer *r,const char *path)
{
    SDL_Surface *raw=SDL_LoadBMP(path);
    if(!raw)return NULL;
    SDL_Surface *s=SDL_ConvertSurfaceFormat(raw,SDL_PIXELFORMAT_ARGB8888,0);
    SDL_FreeSurface(raw);
    if(!s)return NULL;
    if(SDL_LockSurface(s)){SDL_FreeSurface(s);return NULL;}
    for(int y=0;y<s->h;y++){
        Uint32 *px=(Uint32 *)((Uint8 *)s->pixels+y*s->pitch);
        for(int x=0;x<s->w;x++)px[x]=((px[x]&255u)<<24)|0x00ffffffu;
    }
    SDL_UnlockSurface(s);
    SDL_SetSurfaceBlendMode(s,SDL_BLENDMODE_BLEND);
    SDL_Texture *t=SDL_CreateTextureFromSurface(r,s);
    SDL_FreeSurface(s);
    if(t)SDL_SetTextureBlendMode(t,SDL_BLENDMODE_BLEND);
    return t;
}
static SDL_Texture *load_picture(SDL_Renderer *r,const char *path)
{
    SDL_Surface *s=SDL_LoadBMP(path);
    if(!s)return NULL;
    SDL_Texture *t=SDL_CreateTextureFromSurface(r,s);
    SDL_FreeSurface(s);
    return t;
}

static bool valid_name(const char *name)
{
    if (strlen(name) != 46 || name[9] != '-') return false;
    for (size_t i = 0; i < 46; i++) {
        unsigned char c = name[i];
        if (i == 9 || i == 18 || i == 23 || i == 28 || i == 33) {
            if (c != '-') return false;
        } else if (!isdigit(c) && (i < 9 || c < 'a' || c > 'f')) {
            return false;
        }
    }
    return true;
}

static void incident_path(char path[120], const Incident *incident, const char *filename)
{
    snprintf(path, 120, "reboot-logs/incidents/%s/%s", incident->name, filename);
}

static bool read_line(FILE *file, char *out, int size)
{
    if (!fgets(out, size, file)) return false;
    char *end = strchr(out, '\n');
    if (!end) {
        int c;
        do { c = fgetc(file); } while (c != EOF && c != '\n');
    } else {
        *end = 0;
    }
    for (char *p = out; *p; p++) if ((unsigned char)*p < 32 || (unsigned char)*p > 126) *p = '?';
    return true;
}

static bool read_incident(Incident *incident, const char *name)
{
    char path[120];
    memcpy(incident->name, name, sizeof(incident->name));
    incident_path(path, incident, "notice.txt");
    FILE *file = fopen(path, "r");
    if (!file) return false;
    bool valid = read_line(file, incident->time, sizeof(incident->time)) &&
        read_line(file, incident->cause, sizeof(incident->cause)) &&
        read_line(file, incident->confidence, sizeof(incident->confidence)) &&
        read_line(file, incident->storage, sizeof(incident->storage));
    incident->classification[0]=0;
    if(valid)read_line(file,incident->classification,sizeof(incident->classification));
    fclose(file);
    incident_path(path, incident, "read");
    incident->read = access(path, F_OK) == 0;
    return valid;
}

static int newest_first(const void *left, const void *right)
{
    const Incident *a = left, *b = right;
    return strcmp(b->name, a->name);
}

static void load_history(RebootUI *ui)
{
    ui->count = 0;
    ui->total = 0;
    ui->selected = 0;
    ui->first = 0;
    strcpy(ui->last_boot, "Unavailable");
    FILE *file = fopen("reboot-logs/last-boot.txt", "r");
    if (file) {
        char value[48];
        if (read_line(file, value, sizeof(value)) && read_line(file, value, sizeof(value))) {
            unsigned long total = strtoul(value, NULL, 10);
            if (total < 1000000000UL) ui->total = (unsigned)total;
            read_line(file, ui->last_boot, sizeof(ui->last_boot));
        }
        fclose(file);
    }
    DIR *dir = opendir("reboot-logs/incidents");
    if (dir) {
        struct dirent *entry;
        while ((entry = readdir(dir))) {
            if (!valid_name(entry->d_name)) continue;
            Incident incident;
            if (!read_incident(&incident, entry->d_name)) continue;
            unsigned total = (unsigned)strtoul(incident.name, NULL, 10);
            if (total > ui->total) ui->total = total;
            if (ui->count < RETAINED) {
                ui->incidents[ui->count++] = incident;
            } else if (newest_first(&incident, &ui->incidents[RETAINED - 1]) < 0) {
                ui->incidents[RETAINED - 1] = incident;
            }
            qsort(ui->incidents, ui->count, sizeof(Incident), newest_first);
        }
        closedir(dir);
    }
}

static bool acknowledge(Incident *incident)
{
    if (incident->read) return true;
    char path[120];
    incident_path(path, incident, "read");
    FILE *marker = fopen(path, "a");
    if (!marker) return false;
    if (fclose(marker)) return false;
    incident->read = true;
    return true;
}

static void open_report_file(RebootUI *ui, const char *path, Incident *incident, enum view return_to)
{
    char buffer[COLUMNS + 1];
    FILE *file = fopen(path, "r");
    if (!file) {
        strcpy(ui->error, "Report file unavailable.");
        return;
    }
    ui->top = 0;
    ui->lines = 0;
    int c, column = 0;
    while (ui->lines < MAX_LINES - 1 && (c = fgetc(file)) != EOF) {
        if (c == '\r') continue;
        if (c == '\n') {
            buffer[column] = 0;
            strcpy(ui->report[ui->lines++], buffer);
            column = 0;
            continue;
        }
        if (column == COLUMNS) {
            int split=column;
            if(c!=' '){
                while(split>0 && buffer[split-1]!=' ')split--;
                if(split==0)split=column;
            }
            memcpy(ui->report[ui->lines],buffer,(size_t)split);
            ui->report[ui->lines++][split]=0;
            memmove(buffer,buffer+split,(size_t)(column-split));
            column-=split;
            if(c==' ' && !column)continue;
        }
        buffer[column++] = c >= 32 && c <= 126 ? (char)c : (c == '\t' ? ' ' : '?');
    }
    if (column) {
        buffer[column] = 0;
        strcpy(ui->report[ui->lines++], buffer);
    }
    if (ui->lines == MAX_LINES - 1) strcpy(ui->report[ui->lines++], "[Remaining lines in report.txt]");
    bool failed = ferror(file) != 0;
    fclose(file);
    if (failed) {
        strcpy(ui->error, "Report file could not be read.");
        return;
    }
    ui->return_to = return_to;
    ui->view = REPORT;
    if (incident && !acknowledge(incident)) strcpy(ui->error, "Could not save read status.");
}
static void open_report(RebootUI *ui, Incident *incident, enum view return_to)
{
    char path[120];
    incident_path(path,incident,"report.txt");
    open_report_file(ui,path,incident,return_to);
}
static void open_boot_details(RebootUI *ui)
{
    if (access("reboot-logs/last-transition.txt",R_OK)==0)
        open_report_file(ui,"reboot-logs/last-transition.txt",NULL,HISTORY);
    else {
        ui->top=0;ui->lines=4;ui->return_to=HISTORY;ui->view=REPORT;
        snprintf(ui->report[0],COLUMNS+1,"Last observed boot: %s",ui->last_boot);
        snprintf(ui->report[1],COLUMNS+1,"Detected crash records: %u",ui->total);
        strcpy(ui->report[2],"Detailed transition evidence is not available for this boot.");
        strcpy(ui->report[3],"The one-shot collector records it on the next boot.");
    }
}


static const char *checked_state(const char *value)
{
    if(!strcmp(value,"on") || !strcmp(value,"off") ||
       !strcmp(value,"recovery") || !strcmp(value,"external"))return value;
    return "unknown";
}
static void query_protection(ProtectionSnapshot *p)
{
    strcpy(p->irq,"unknown");strcpy(p->console,"unknown");
    strcpy(p->mode,"invalid");strcpy(p->ci,"invalid");strcpy(p->cc,"invalid");
    strcpy(p->saved_irq,"invalid");strcpy(p->saved_console,"invalid");
    const char *command=
        "timeout -k 1 3 /bin/sh -c '"
        "/bin/sh ./irq-split.sh state || echo unknown; "
        "/bin/sh ./console-guard.sh state || echo unknown; "
        "/bin/sh ./protection-policy.sh profile || echo invalid' 2>/dev/null";
    FILE *f=popen(command,"r");
    if(!f)return;
    char irq[32],console[32],v[64],mode[8],a[8],b[8],tail[2];
    bool ok=read_line(f,irq,sizeof(irq)) && read_line(f,console,sizeof(console)) &&
            read_line(f,v,sizeof(v)) && fgetc(f)==EOF && !ferror(f);
    int rc=pclose(f);
    if(!ok || rc!=0)return;
    strcpy(p->irq,checked_state(irq));
    strcpy(p->console,checked_state(console));
    if(sscanf(v,"%7s %7s %7s %1s",mode,a,b,tail)==3 &&
       (!strcmp(mode,"maximum") || !strcmp(mode,"custom") || !strcmp(mode,"off")) &&
       (!strcmp(a,"on") || !strcmp(a,"off")) && (!strcmp(b,"on") || !strcmp(b,"off"))){
        strcpy(p->mode,mode);strcpy(p->ci,a);strcpy(p->cc,b);
        strcpy(p->saved_irq,!strcmp(mode,"maximum")?"on":!strcmp(mode,"off")?"off":a);
        strcpy(p->saved_console,!strcmp(mode,"maximum")?"on":!strcmp(mode,"off")?"off":b);
    }
}
static void copy_protection(RebootUI *ui,const ProtectionSnapshot *p)
{
    strcpy(ui->irq_state,p->irq);strcpy(ui->console_state,p->console);
    strcpy(ui->profile,p->mode);strcpy(ui->custom_irq,p->ci);strcpy(ui->custom_console,p->cc);
    strcpy(ui->irq_saved,p->saved_irq);strcpy(ui->console_saved,p->saved_console);
}
static bool is_custom(const RebootUI *ui){return !strcmp(ui->profile,"custom");}
static void query_sftp(char live[8],char saved[8])
{
    strcpy(live,"unknown");strcpy(saved,"unknown");
    FILE *p=popen("/bin/sh ./sftp-control.sh state 2>/dev/null","r");
    if(!p)return;
    char v[32],a[8],b[8],tail[2];
    bool ok=read_line(p,v,sizeof(v));
    int rc=pclose(p);
    if(ok && rc==0 && sscanf(v,"%7s %7s %1s",a,b,tail)==2 &&
       (!strcmp(a,"on") || !strcmp(a,"off") || !strcmp(a,"unknown")) &&
       (!strcmp(b,"on") || !strcmp(b,"off") || !strcmp(b,"unknown"))) {
        strcpy(live,a);strcpy(saved,b);
    }
}
static void read_sftp(RebootUI *ui)
{
    if(!ui->simulation)query_sftp(ui->sftp_state,ui->sftp_saved);
}
static void read_live(RebootUI *ui)
{
    if(ui->simulation)return;
    ProtectionSnapshot p;
    query_protection(&p);
    copy_protection(ui,&p);
    read_sftp(ui);
}
static void open_history(RebootUI *ui)
{
    load_history(ui);
    ui->history_boot=true;ui->history_clear=false;ui->history_header_clear=false;
    ui->view=HISTORY;
}

enum { POWER_REFRESH_MS=2000, POWER_FRESH_MS=5000 };

static bool power_view(const RebootUI *ui)
{
    return ui->view==POWER_CONFIRM || ui->view==POWER_FINAL;
}
static bool power_usable(const RebootUI *ui)
{
    return ui->power_known && ui->power_ready && !ui->power_locked &&
        !ui->power_final_pending &&
        SDL_GetTicks()-ui->power_verified_at<POWER_FRESH_MS;
}
static int wake_count(void)
{
    FILE *f=fopen("/sys/kernel/debug/suspend_stats","r");
    if(!f)return -1;
    char line[100];int value=-1;
    while(fgets(line,sizeof(line),f))if(sscanf(line,"success: %d",&value)==1)break;
    fclose(f);return value;
}
static int power_worker(void *arg)
{
    PowerJob *j=arg;
    j->ready=false;
    strcpy(j->status,"Safe Shutdown preflight unavailable.");
    if(j->simulate){
        SDL_Delay(120);
        j->ready=j->simulated_ready;
        strcpy(j->status,j->ready?"Ready (vfat): no writable SD file (simulation).":
                                  "Safe Shutdown: USB connected (simulation).");
    }else{
        /* Only the read-only check is time-limited, never request/commit.
         * timeout is present on the verified StockOS BusyBox 1.36.1. */
        FILE *p=popen("/usr/bin/timeout -k 1 8 /bin/sh ./safe-shutdown.sh check 2>&1","r");
        char v[180]="";
        bool ok=p && read_line(p,v,sizeof(v));
        if(p){
            char rest[180];
            while(read_line(p,rest,sizeof(rest))) { }
        }
        int rc=p?pclose(p):-1;
        if(ok && v[0])snprintf(j->status,sizeof(j->status),"%s",v);
        j->ready=ok && rc==0 && !strncmp(v,"Ready (",7);
        if(!j->ready && !strncmp(j->status,"Ready (",7))
            strcpy(j->status,"Safety check did not complete successfully.");
    }
    j->completed_at=SDL_GetTicks();
    SDL_AtomicSet(&j->done,1);
    return 0;
}
static bool power_start(RebootUI *ui)
{
    if(ui->power_thread || !power_view(ui) || ui->power_locked ||
       !ui->power_refresh_enabled || ui->shutdown_requested)return false;
    PowerJob *j=&ui->power_job;
    j->generation=ui->power_generation;
    j->final=ui->power_final_pending;
    j->simulate=ui->simulation;
    j->simulated_ready=ui->power_sim_ready;
    SDL_AtomicSet(&j->done,0);
    ui->power_next_check=SDL_GetTicks()+POWER_REFRESH_MS;
    ui->power_thread=SDL_CreateThread(power_worker,"power-preflight",j);
    if(!ui->power_thread){
        ui->power_ready=false;ui->power_known=true;
        ui->power_verified_at=SDL_GetTicks();
        ui->power_final_pending=false;ui->confirm_choice=0;
        strcpy(ui->power_status,"Unable to start safety check. Shutdown blocked.");
    }
    return true;
}
static void power_invalidate(RebootUI *ui)
{
    ++ui->power_generation;
    ui->power_ready=false;ui->power_known=false;
    ui->power_final_pending=false;ui->confirm_choice=0;
}
static void open_power(RebootUI *ui)
{
    power_invalidate(ui);
    ui->power_refresh_enabled=true;
    ui->view=POWER_CONFIRM;
    ui->power_next_check=SDL_GetTicks();
    strcpy(ui->power_status,"Checking current connections...");
    power_start(ui);
}
static void leave_power(RebootUI *ui)
{
    power_invalidate(ui);
    ui->power_refresh_enabled=false;
    ui->view=HOME;
    /* Any already-running read-only check is collected by poll/destroy.
     * No new check is scheduled outside the two power views. */
}
static void open_power_final(RebootUI *ui)
{
    ui->view=POWER_FINAL;
    ui->confirm_choice=0; /* Explicit second confirmation, always Cancel. */
}
static void power_authorize(RebootUI *ui)
{
    /* Always launch a new check AFTER the final button press. The previous
     * periodic worker, if any, can never authorize this new generation. */
    power_invalidate(ui);
    ui->power_final_pending=true;
    ui->power_next_check=SDL_GetTicks();
    strcpy(ui->power_status,"Checking again before shutdown...");
    power_start(ui);
}
static bool power_poll(RebootUI *ui)
{
    bool redraw=false;
    Uint32 now=SDL_GetTicks();
    if(ui->power_thread && SDL_AtomicGet(&ui->power_job.done)){
        SDL_WaitThread(ui->power_thread,NULL);ui->power_thread=NULL;
        PowerJob *j=&ui->power_job;
        if(power_view(ui) && ui->power_refresh_enabled && !ui->power_locked &&
           j->generation==ui->power_generation){
            bool fresh=now-j->completed_at<POWER_FRESH_MS;
            ui->power_known=true;ui->power_ready=j->ready && fresh;
            ui->power_verified_at=j->completed_at;
            snprintf(ui->power_status,sizeof(ui->power_status),"%s",
                     fresh?j->status:"Safety check result expired. Shutdown blocked.");
            if(!ui->power_ready)ui->confirm_choice=0;
            if(j->final && ui->power_final_pending){
                ui->power_final_pending=false;
                if(ui->power_ready && ui->view==POWER_FINAL)ui->shutdown_requested=true;
                else ui->confirm_choice=0;
            }
            redraw=true;
        }
    }
    if(!power_view(ui) || !ui->power_refresh_enabled || ui->power_locked ||
       ui->shutdown_requested)return redraw;
    if(ui->power_known && now-ui->power_verified_at>=POWER_FRESH_MS){
        ui->power_ready=false;ui->power_known=false;ui->confirm_choice=0;
        strcpy(ui->power_status,"Safety check expired. Checking again...");
        redraw=true;
    }
    if(!ui->power_thread && (ui->power_final_pending ||
                             (Sint32)(now-ui->power_next_check)>=0))
        redraw=power_start(ui) || redraw;
    return redraw;
}

RebootUI *reboot_ui_create(SDL_Renderer *renderer)
{
    RebootUI *ui=calloc(1,sizeof(*ui));
    if(!ui) return NULL;
    ui->report=calloc(MAX_LINES,sizeof(*ui->report));
    ui->r=renderer;
    ui->font=load_mask(renderer,"report-font.bmp");
    ui->icons=load_mask(renderer,"states.bmp");
    ui->backdrop=load_picture(renderer,"panel.bmp");
    if(!ui->report || !ui->font || !ui->icons || !ui->backdrop) {
        reboot_ui_destroy(ui);return NULL;
    }
    SDL_SetTextureScaleMode(ui->icons,SDL_ScaleModeLinear);
    load_history(ui);
    ui->wake_count=wake_count();
    read_live(ui);
    ui->next_sample=SDL_GetTicks()+2500;
    ui->tab_custom=strcmp(ui->profile,"maximum")!=0;
    ui->menu_choice=ui->tab_custom?1:0;
    ui->home_column=ui->tab_custom?1:0;
    const char *power=getenv("BRICKPRO_POWER_STATUS");
    if(power) {
        ui->menu_choice=4;
        ui->view=POWER_CONFIRM;
        snprintf(ui->power_status,sizeof(ui->power_status),"%.175s",power);
        return ui;
    }
    for(int i=0;i<ui->count;i++) {
        if(ui->incidents[i].read) continue;
        ui->selected=i;
        ui->view=NOTICE;
        ui->notice_choice=0;
        break;
    }
    return ui;
}

void reboot_ui_destroy(RebootUI *ui)
{
    if(!ui) return;
    /* Join a finite foreground operation before releasing its job storage. */
    if(ui->card_thread){
        SDL_AtomicSet(&ui->card_job.cancel,1);
        SDL_WaitThread(ui->card_thread,NULL);
    }
    if(ui->live_thread) SDL_WaitThread(ui->live_thread,NULL);
    if(ui->sftp_thread) SDL_WaitThread(ui->sftp_thread,NULL);
    if(ui->policy_thread) SDL_WaitThread(ui->policy_thread,NULL);
    if(ui->power_thread) SDL_WaitThread(ui->power_thread,NULL);
    if(ui->font) SDL_DestroyTexture(ui->font);
    if(ui->icons) SDL_DestroyTexture(ui->icons);
    if(ui->backdrop) SDL_DestroyTexture(ui->backdrop);
    free(ui->report); free(ui);
}

bool reboot_ui_active(const RebootUI *ui) { return ui->view!=HOME; }
bool reboot_ui_shutdown_requested(const RebootUI *ui) { return ui->shutdown_requested; }
bool reboot_ui_exit_requested(const RebootUI *ui) { return ui->exit_requested; }
bool reboot_ui_power_locked(const RebootUI *ui) { return ui->power_locked; }
bool reboot_ui_busy(const RebootUI *ui) { return ui->sftp_thread!=NULL || ui->policy_thread!=NULL; }
int reboot_ui_wait_ms(const RebootUI *ui)
{
    if(reboot_ui_busy(ui) || ui->live_thread || ui->card_thread)return 40;
    if(ui->view==HOME && !ui->power_thread){
        Sint32 remaining=(Sint32)(ui->next_sample-SDL_GetTicks());
        return remaining>0?remaining:1;
    }
    return power_view(ui) || ui->power_thread ? 100 : 1000;
}
static void wake_reconcile(RebootUI *ui);
static int sample_live(void *arg)
{
    RebootUI *ui=arg;
    ui->sampled_wake=wake_count();
    query_protection(&ui->observed);
    SDL_AtomicSet(&ui->live_done,1);
    return 0;
}

static bool poll_live(RebootUI *ui)
{
    bool changed=false;
    if(ui->live_thread && SDL_AtomicGet(&ui->live_done)){
        SDL_WaitThread(ui->live_thread,NULL);
        ui->live_thread=NULL;
        ui->next_sample=SDL_GetTicks()+2500;
        ProtectionSnapshot *p=&ui->observed;
        if(ui->sampled_generation==ui->live_generation && ui->view==HOME &&
           !reboot_ui_busy(ui)){
            changed=strcmp(ui->irq_state,p->irq) || strcmp(ui->console_state,p->console) ||
                    strcmp(ui->profile,p->mode) || strcmp(ui->custom_irq,p->ci) ||
                    strcmp(ui->custom_console,p->cc);
            if(changed)copy_protection(ui,p);
            if(ui->sampled_wake>=0){
                bool woke=ui->wake_count>=0 && ui->sampled_wake>ui->wake_count;
                ui->wake_count=ui->sampled_wake;
                bool console_drift=!strcmp(p->console,"recovery") &&
                                   !strcmp(p->saved_console,"on");
                if(woke && !ui->simulation && (console_drift || !strcmp(p->irq,"recovery"))){
                    wake_reconcile(ui);changed=true;
                }
            }
        }
    }
    if(ui->view==HOME && !ui->simulation && !ui->live_thread && !reboot_ui_busy(ui) &&
       !ui->power_thread && SDL_TICKS_PASSED(SDL_GetTicks(),ui->next_sample)){
        ui->sampled_generation=ui->live_generation;
        ui->next_sample=SDL_GetTicks()+2500;
        SDL_AtomicSet(&ui->live_done,0);
        ui->live_thread=SDL_CreateThread(sample_live,"protection-status",ui);
    }
    return changed;
}

static void start_card(RebootUI *ui,bool deep)
{
    if(ui->card_thread || ui->simulation)return;
    ui->card_job.result=(CardResult){.deep=deep};
    SDL_AtomicSet(&ui->card_job.done,0);
    SDL_AtomicSet(&ui->card_job.cancel,0);
    ui->card_thread=SDL_CreateThread(sd_worker,"card-check",&ui->card_job);
    if(!ui->card_thread)ui->health=(CardResult){.status=CARD_UNKNOWN};
}
void reboot_ui_card_on_open(RebootUI *ui)
{
    if(ui->card_started || ui->simulation)return;
    ui->card_started=true;
    start_card(ui,false);
}
bool reboot_ui_poll(RebootUI *ui)
{
    bool redraw=power_poll(ui);
    if(ui->card_thread && SDL_AtomicGet(&ui->card_job.done)){
        SDL_WaitThread(ui->card_thread,NULL);
        ui->card_thread=NULL;
        if(!SDL_AtomicGet(&ui->card_job.cancel))ui->health=ui->card_job.result;
        if(ui->view==HOME || ui->view==SD_HEALTH)redraw=true;
    }
    if(poll_live(ui))redraw=true;
    if(ui->policy_thread && SDL_AtomicGet(&ui->policy_job.done)){
        SDL_WaitThread(ui->policy_thread,NULL);ui->policy_thread=NULL;
        copy_protection(ui,&ui->policy_job.after);
        snprintf(ui->error,sizeof(ui->error),"%s",ui->policy_job.result);
        return true;
    }
    if(!ui->sftp_thread || !SDL_AtomicGet(&ui->sftp_job.done))return redraw;
    SDL_WaitThread(ui->sftp_thread,NULL);
    ui->sftp_thread=NULL;
    strcpy(ui->sftp_state,ui->sftp_job.live);
    strcpy(ui->sftp_saved,ui->sftp_job.saved);
    snprintf(ui->error,sizeof(ui->error),"%s",ui->sftp_job.result);
    return true;
}

enum { MODE_MAXIMUM, MODE_CUSTOM, MODE_OFF, IRQ_ON, IRQ_OFF, CONSOLE_ON, CONSOLE_OFF,
       PRESET_IRQ_ON, PRESET_IRQ_OFF, PRESET_CONSOLE_ON, PRESET_CONSOLE_OFF, WAKE_RECONCILE };
static const char *policy_commands[]={
    "/bin/sh ./protection-policy.sh set-mode maximum",
    "/bin/sh ./protection-policy.sh set-mode custom",
    "/bin/sh ./protection-policy.sh set-mode off",
    "/bin/sh ./protection-policy.sh set irq on",
    "/bin/sh ./protection-policy.sh set irq off",
    "/bin/sh ./protection-policy.sh set console on",
    "/bin/sh ./protection-policy.sh set console off",
    "/bin/sh ./protection-policy.sh set-preset irq on",
    "/bin/sh ./protection-policy.sh set-preset irq off",
    "/bin/sh ./protection-policy.sh set-preset console on",
    "/bin/sh ./protection-policy.sh set-preset console off",
    "/bin/sh ./protection-policy.sh reconcile"
};
static bool preset_action(int action){return action>=PRESET_IRQ_ON && action<=PRESET_CONSOLE_OFF;}
static void simulate_policy(ProtectionSnapshot *p,int action)
{
    if(action==MODE_MAXIMUM)strcpy(p->mode,"maximum");
    else if(action==MODE_CUSTOM)strcpy(p->mode,"custom");
    else if(action==MODE_OFF)strcpy(p->mode,"off");
    else if(action==IRQ_ON || action==IRQ_OFF || action==PRESET_IRQ_ON || action==PRESET_IRQ_OFF)
        strcpy(p->ci,(action==IRQ_ON || action==PRESET_IRQ_ON)?"on":"off");
    else if(action==CONSOLE_ON || action==CONSOLE_OFF || action==PRESET_CONSOLE_ON || action==PRESET_CONSOLE_OFF)
        strcpy(p->cc,(action==CONSOLE_ON || action==PRESET_CONSOLE_ON)?"on":"off");
    if(preset_action(action))return; /* Inactive Custom edits cannot affect live mode. */
    strcpy(p->saved_irq,!strcmp(p->mode,"maximum")?"on":!strcmp(p->mode,"off")?"off":p->ci);
    strcpy(p->saved_console,!strcmp(p->mode,"maximum")?"on":!strcmp(p->mode,"off")?"off":p->cc);
    strcpy(p->irq,p->saved_irq);strcpy(p->console,p->saved_console);
}
static void capture_protection(RebootUI *ui,ProtectionSnapshot *p)
{
    strcpy(p->mode,ui->profile);strcpy(p->ci,ui->custom_irq);strcpy(p->cc,ui->custom_console);
    strcpy(p->irq,ui->irq_state);strcpy(p->console,ui->console_state);
    strcpy(p->saved_irq,ui->irq_saved);strcpy(p->saved_console,ui->console_saved);
}
static int policy_worker(void *arg)
{
    ProtectionJob *j=arg;
    if(j->simulate){
        SDL_Delay(300);j->after=j->before;simulate_policy(&j->after,j->action);
        strcpy(j->result,"Simulation complete.");
    }else{
        query_protection(&j->after);
        if(strcmp(j->before.mode,j->after.mode) || strcmp(j->before.ci,j->after.ci) ||
           strcmp(j->before.cc,j->after.cc) || strcmp(j->before.irq,j->after.irq) ||
           strcmp(j->before.console,j->after.console)){
            strcpy(j->result,"Protection state changed. Review and press A again.");
        }else{
            int rc=system(policy_commands[j->action]);
            query_protection(&j->after);
            if(preset_action(j->action) && !rc && !strcmp(j->after.mode,j->before.mode))
                strcpy(j->result,"Custom preset saved. Active protection unchanged.");
            else if(rc || strcmp(j->after.irq,j->after.saved_irq) ||
               strcmp(j->after.console,j->after.saved_console))
                strcpy(j->result,"Protection incomplete. Unsafe changes refused; review saved/live state.");
            else strcpy(j->result,"Protection settings verified.");
        }
    }
    SDL_AtomicSet(&j->done,1);return 0;
}
static void begin_policy_job(RebootUI *ui,int action,bool async_simulation)
{
    if(reboot_ui_busy(ui))return;
    ui->live_generation++;
    ProtectionJob *j=&ui->policy_job;
    capture_protection(ui,&j->before);
    j->action=action;j->simulate=ui->simulation;
    if(ui->simulation && !async_simulation){
        j->after=j->before;simulate_policy(&j->after,action);copy_protection(ui,&j->after);return;
    }
    SDL_AtomicSet(&j->done,0);
    ui->policy_thread=SDL_CreateThread(policy_worker,"protection-policy",j);
    strcpy(ui->error,ui->policy_thread?"Applying protection settings...":"Unable to start protection task.");
}
static void wake_reconcile(RebootUI *ui){begin_policy_job(ui,WAKE_RECONCILE,false);}
static void toggle_master(RebootUI *ui)
{
    if(strcmp(ui->profile,"maximum") && strcmp(ui->profile,"custom") && strcmp(ui->profile,"off")){
        strcpy(ui->error,"Invalid saved settings. No changes.");return;
    }
    const char *want=ui->tab_custom?"custom":"maximum";
    begin_policy_job(ui,!strcmp(ui->profile,want)?MODE_OFF:ui->tab_custom?MODE_CUSTOM:MODE_MAXIMUM,false);
}
static void toggle(RebootUI *ui,bool console)
{
    const char *saved=console?ui->custom_console:ui->custom_irq;
    if(!ui->tab_custom || (strcmp(saved,"on") && strcmp(saved,"off")) ||
       (strcmp(ui->profile,"maximum") && strcmp(ui->profile,"custom") && strcmp(ui->profile,"off"))){
        strcpy(ui->error,"Custom settings unavailable.");return;
    }
    bool on=!strcmp(saved,"off"),active=is_custom(ui);
    int action=console?(active?(on?CONSOLE_ON:CONSOLE_OFF):(on?PRESET_CONSOLE_ON:PRESET_CONSOLE_OFF)):
                       (active?(on?IRQ_ON:IRQ_OFF):(on?PRESET_IRQ_ON:PRESET_IRQ_OFF));
    begin_policy_job(ui,action,false);
}
static bool sftp_enable(const char *live,const char *saved)
{
    return !strcmp(live,"off") && !strcmp(saved,"off");
}
static int sftp_worker(void *data)
{
    SftpJob *job=data;
    if(job->simulate){
        /* Isolated SDL smoke case: delay proves navigation/rendering stay
           independent of an outstanding transaction; never runs a command. */
        SDL_Delay(300);
        const char *want=sftp_enable(job->before_live,job->before_saved)?"on":"off";
        strcpy(job->live,want);strcpy(job->saved,want);
        strcpy(job->result,"Simulation complete.");
    }else{
        query_sftp(job->live,job->saved);
        if(!strcmp(job->live,"unknown") || !strcmp(job->saved,"unknown")){
            strcpy(job->result,"Unverified SFTPGo or startup config. No changes.");
        }else if(strcmp(job->live,job->before_live) || strcmp(job->saved,job->before_saved)){
            /* A displayed stale state must never silently invert intent. */
            strcpy(job->result,"SFTPGo state changed. Review it and press A again.");
        }else{
            bool enable=sftp_enable(job->live,job->saved);
            const char *want=enable?"on":"off";
            FILE *p=popen(enable?"/bin/sh ./sftp-control.sh set on 2>&1":
                                 "/bin/sh ./sftp-control.sh set off 2>&1","r");
            char last[120]="",v[120];
            if(p){while(read_line(p,v,sizeof(v)))if(v[0])snprintf(last,sizeof(last),"%s",v);}
            int rc=p?pclose(p):-1;
            query_sftp(job->live,job->saved);
            if(rc || strcmp(job->live,want) || strcmp(job->saved,want))
                snprintf(job->result,sizeof(job->result),"%s",last[0]?last:"SFTPGo state not verified.");
            else strcpy(job->result,enable?"SFTPGo ON. Turn off when not in use.":"SFTPGo OFF. Auto-start disabled.");
        }
    }
    /* Worker touches only its own job; SDL renderer and menu remain on UI thread. */
    SDL_AtomicSet(&job->done,1);
    return 0;
}
static void begin_sftp_job(RebootUI *ui)
{
    if(ui->sftp_thread)return;
    ui->live_generation++;
    SftpJob *job=&ui->sftp_job;
    strcpy(job->before_live,ui->sftp_state);
    strcpy(job->before_saved,ui->sftp_saved);
    job->simulate=ui->simulation;
    SDL_AtomicSet(&job->done,0);
    ui->sftp_thread=SDL_CreateThread(sftp_worker,"sftp-control",job);
    if(!ui->sftp_thread)strcpy(ui->error,"Unable to start SFTPGo task. No changes.");
    else strcpy(ui->error,"Checking SFTPGo; please wait for verification...");
}
static void toggle_sftp(RebootUI *ui)
{
    if(ui->simulation){
        if(!strcmp(ui->sftp_state,"unknown") || !strcmp(ui->sftp_saved,"unknown"))return;
        const char *want=sftp_enable(ui->sftp_state,ui->sftp_saved)?"on":"off";
        strcpy(ui->sftp_state,want);strcpy(ui->sftp_saved,want);
        return;
    }
    begin_sftp_job(ui);
}
static void clear_reports(RebootUI *ui)
{
    if(ui->simulation) {ui->count=0;ui->selected=0;ui->first=0;}
    else {
        int rc=system("/bin/sh ./reboot-report.sh --clear-history");
        load_history(ui);
        if(rc || ui->count)strcpy(ui->error,"Clear incomplete; lifetime count and dedup retained.");
    }
    ui->history_boot=true;ui->history_clear=false;ui->history_header_clear=false;ui->view=HISTORY;
}

/* Navigation follows the visible grid. The full-width center row retains
 * the previously selected column, so a vertical round trip is predictable. */
/* 0/1: view-only tabs, 7: master, 5/6: Custom presets, 2: service, 3/4: actions. */
static void home_move(RebootUI *ui,enum reboot_key key)
{
    int m=ui->menu_choice;
    switch(key){
        case LEFT:
            if(m==1){m=0;ui->tab_custom=false;ui->home_column=0;}
            else if(m==4){m=3;ui->home_column=0;}
            break;
        case RIGHT:
            if(m==0){m=1;ui->tab_custom=true;ui->home_column=1;}
            else if(m==3){m=4;ui->home_column=1;}
            break;
        case UP:
            if(m==3 || m==4)m=8;
            else if(m==8)m=2;
            else if(m==2)m=ui->tab_custom?6:7;
            else if(m==6)m=5;
            else if(m==5)m=7;
            else if(m==7)m=ui->tab_custom?1:0;
            break;
        case DOWN:
            if(m==0 || m==1)m=7;
            else if(m==7)m=ui->tab_custom?5:2;
            else if(m==5)m=6;
            else if(m==6)m=2;
            else if(m==2)m=8;
            else if(m==8)m=3+ui->home_column;
            break;
        default:break;
    }
    ui->menu_choice=m;
}
/* The history header is two side-by-side actions, not list entries.
 * Page jumps are confined to report rows, never to destructive actions. */
static void history_move(RebootUI *ui,enum reboot_key key)
{
    int row=ui->history_boot?-2:ui->history_clear?-1:ui->selected;
    if(row<0){
        if(key==LEFT)row=-2;
        else if(key==RIGHT)row=-1;
        else if(key==DOWN && ui->count>0)row=0;
    }else{
        if(key==UP)row=row==0?(ui->history_header_clear?-1:-2):row-1;
        else if(key==DOWN && row<ui->count-1)row++;
        else if(key==LEFT){row-=ROWS;if(row<0)row=0;}
        else if(key==RIGHT){row+=ROWS;if(row>=ui->count)row=ui->count-1;}
    }
    ui->history_boot=row==-2;ui->history_clear=row==-1;
    if(row<0){
        ui->history_header_clear=row==-1;
        ui->selected=0;ui->first=0;
    }else{
        ui->selected=row;
        if(ui->selected<ui->first)ui->first=ui->selected;
        if(ui->selected>=ui->first+ROWS)ui->first=ui->selected-ROWS+1;
    }
}
bool reboot_ui_key(RebootUI *ui,enum reboot_key key)
{
    if(key==NO_KEY) return false;
    if(reboot_ui_busy(ui))return true; /* Never queue a second mutation or exit. */
    ui->error[0]=0;
    switch(ui->view) {
        case HOME:
            if(key==BACK) {ui->confirm_choice=0;ui->view=EXIT_CONFIRM;return true;}
            home_move(ui,key);
            if(key==OPEN) {
                if(ui->menu_choice==0) ui->tab_custom=false;
                else if(ui->menu_choice==1) ui->tab_custom=true;
                else if(ui->menu_choice==7) toggle_master(ui);
                else if(ui->menu_choice==5) toggle(ui,false);
                else if(ui->menu_choice==6) toggle(ui,true);
                else if(ui->menu_choice==2) toggle_sftp(ui);
                else if(ui->menu_choice==3) open_history(ui);
                else if(ui->menu_choice==8) ui->view=SD_HEALTH;
                else if(ui->card_thread)strcpy(ui->error,"Finishing card check. Press A again shortly.");
                else open_power(ui);
            }
            return true;
        case SD_HEALTH:
            if(key==BACK){
                if(ui->card_thread && ui->card_job.result.deep)SDL_AtomicSet(&ui->card_job.cancel,1);
                ui->view=HOME;
            }else if(key==OPEN && !ui->card_thread){
                bool supported=ui->health.fat32 && !ui->health.ro && ui->health.status!=CARD_IO;
                start_card(ui,supported);
            }
            return true;
        case NOTICE:
            if(key==LEFT || key==UP) ui->notice_choice=0;
            if(key==RIGHT || key==DOWN) ui->notice_choice=1;
            if(key==BACK) ui->view=HOME;
            if(key==OPEN) {
                Incident *i=&ui->incidents[ui->selected];
                if(ui->notice_choice==0) open_report(ui,i,HOME);
                else if(acknowledge(i)) ui->view=HOME;
                else strcpy(ui->error,"Could not save read status.");
            }
            return true;
        case HISTORY: {
            if(key==BACK) {ui->view=HOME;ui->next_sample=SDL_GetTicks();return true;}
            history_move(ui,key);
            if(key==OPEN) {
                if(ui->history_boot)open_boot_details(ui);
                else if(ui->history_clear) {
                    if(ui->count){ui->confirm_choice=0;ui->view=CLEAR_CONFIRM;}
                    else strcpy(ui->error,"No stored reports to clear.");
                } else if(ui->count)open_report(ui,&ui->incidents[ui->selected],HISTORY);
            }
            return true;
        }
        case CLEAR_CONFIRM:
            if(key==BACK){ui->view=HISTORY;return true;}
            if(key==LEFT || key==UP)ui->confirm_choice=0;
            if(key==RIGHT || key==DOWN)ui->confirm_choice=1;
            if(key==OPEN) {
                if(ui->confirm_choice==1)clear_reports(ui);
                else ui->view=HISTORY;
            }
            return true;
        case REPORT:
            if(key==BACK) ui->view=ui->return_to;
            if(key==UP || key==DOWN || key==LEFT || key==RIGHT) {
                int step=key==UP?-1:key==DOWN?1:key==LEFT?-LINES:LINES;
                int last=ui->lines>LINES?ui->lines-LINES:0;
                ui->top+=step; if(ui->top<0)ui->top=0;if(ui->top>last)ui->top=last;
            }
            return true;
        case EXIT_CONFIRM:
            if(key==BACK) {ui->view=HOME;return true;}
            if(key==LEFT || key==UP)ui->confirm_choice=0;
            if(key==RIGHT || key==DOWN)ui->confirm_choice=1;
            if(key==OPEN) {
                if(ui->confirm_choice==1)ui->exit_requested=true;
                else ui->view=HOME;
            }
            return true;
        case POWER_PROGRESS:
            return true;
        case POWER_CONFIRM:
            if(key==BACK) {leave_power(ui);return true;}
            if(key==LEFT || key==UP)ui->confirm_choice=0;
            if(power_usable(ui) && (key==RIGHT || key==DOWN))ui->confirm_choice=1;
            if(key==OPEN) {
                if(ui->confirm_choice==0)leave_power(ui);
                else if(power_usable(ui))open_power_final(ui);
            }
            return true;
        case POWER_FINAL:
            if(key==BACK) {open_power(ui);return true;}
            if(key==LEFT || key==UP)ui->confirm_choice=0;
            if(power_usable(ui) && (key==RIGHT || key==DOWN))ui->confirm_choice=1;
            if(key==OPEN) {
                if(ui->confirm_choice==0)open_power(ui);
                else if(power_usable(ui))power_authorize(ui);
            }
            return true;
    }
    return false;
}

static void heading(RebootUI *ui,const char *title,const char *sub)
{
    rect(ui,0,0,1024,768,bg);
    rect(ui,0,0,1024,68,card);
    rect(ui,0,67,1024,1,border);
    icon_tile(ui,5,28,13,42,blue,white);
    label(ui,84,17,2,text,"SafeOff");
    const char *ver="StockOS 1.1.1  |  v0.8";
    label(ui,992-measure(ver,1),23,1,muted,ver);
    label(ui,32,79,3,text,title);
    fit(ui,33,127,1,muted,sub,952);
}
static void footer(RebootUI *ui,const char *nav,const char *a,const char *b)
{
    SDL_Rect strip={0,704,1024,64};
    SDL_RenderCopy(ui->r,ui->backdrop,&strip,&strip);
    fit(ui,32,722,1,muted,nav,655);
    fit(ui,762,722,1,text,a,101);
    fit(ui,924,722,1,text,b,76);
}
static const char *friendly_state(const char *s)
{
    if(!strcmp(s,"on"))return "ON";
    if(!strcmp(s,"off"))return "OFF";
    if(!strcmp(s,"external"))return "EXTERNAL";
    if(!strcmp(s,"recovery"))return "DRIFT";
    return "UNKNOWN";
}
static void toggle_track(RebootUI *ui,int x,int y,bool on,SDL_Color ink)
{
    SDL_Color track=on?ink:(SDL_Color){184,195,211,255};
    SDL_Rect src={450,72,62,34},dst={x,y,62,34};
    SDL_SetTextureColorMod(ui->icons,track.r,track.g,track.b);
    SDL_RenderCopy(ui->r,ui->icons,&src,&dst);
    src=(SDL_Rect){516,72,26,26};dst=(SDL_Rect){x+(on?32:4),y+4,26,26};
    SDL_SetTextureColorMod(ui->icons,255,255,255);
    SDL_RenderCopy(ui->r,ui->icons,&src,&dst);
}
static void pill(RebootUI *ui,int x,int y,int w,const char *word,SDL_Color fill,SDL_Color ink)
{
    roundrect(ui,x,y,w,30,15,fill);
    centered(ui,x,y+3,w,1,ink,word);
}
static void mode_segment(RebootUI *ui,int x,bool custom,bool selected)
{
    bool viewed=ui->tab_custom==custom;
    bool chosen=!strcmp(ui->profile,custom?"custom":"maximum");
    bool ok=chosen && !ui->policy_thread && !strcmp(ui->irq_state,ui->irq_saved) &&
        !strcmp(ui->console_state,ui->console_saved) &&
        (!strcmp(ui->irq_state,"on")||!strcmp(ui->console_state,"on"));
    roundrect(ui,x,205,466,42,12,viewed?pale_blue:card);
    const char *name=custom?"Custom":"Maximum";
    int left=x+(466-measure(name,2)-(chosen?110:0))/2;
    label(ui,left,211,2,viewed?blue:muted,name);
    if(chosen)pill(ui,left+measure(name,2)+15,211,95,ok?"Active":"Saved",
                   ok?pale_green:pale_gold,ok?green:gold);
    if(selected)outline_round(ui,x-3,202,472,48,blue);
}
typedef struct { bool on, known; SDL_Color ink; } SwitchVisual;
static SwitchVisual child_visual(const char *preset,const char *live,bool active,bool pending)
{
    bool on=!strcmp(preset,"on"),known=on || !strcmp(preset,"off");
    SDL_Color ink=muted;
    if(on && active && !pending)ink=!strcmp(live,"on")?green:amber;
    return (SwitchVisual){on,known,ink};
}
static void protection_row(RebootUI *ui,int y,int kind,const char *title,const char *live,const char *preset,bool selected)
{
    bool active=is_custom(ui),same=!strcmp(live,preset);
    SwitchVisual v=child_visual(preset,live,active,ui->policy_thread!=NULL);
    panel(ui,32,y,960,50,selected);
    icon_tile(ui,kind,48,y+6,38,pale_blue,blue);
    label(ui,101,y+10,2,text,title);
    char sub[90];
    snprintf(sub,sizeof(sub),"%s %s    /    Live %s",active?"Saved":"Preset",friendly_state(preset),friendly_state(live));
    fit(ui,887-measure(sub,1),y+14,1,active&&!same?gold:muted,sub,462);
    if(v.known)toggle_track(ui,908,y+8,v.on,v.ink);
    else pill(ui,858,y+10,116,"INVALID",pale_gold,gold);
}
static void master_card(RebootUI *ui)
{
    bool active=!strcmp(ui->profile,ui->tab_custom?"custom":"maximum");
    bool known=!strcmp(ui->profile,"off") || !strcmp(ui->profile,"maximum") || is_custom(ui);
    bool match=!strcmp(ui->irq_state,ui->irq_saved) && !strcmp(ui->console_state,ui->console_saved);
    bool any=!strcmp(ui->irq_saved,"on") || !strcmp(ui->console_saved,"on");
    const char *sub=!known?"Invalid":ui->policy_thread?"Applying...":
        active?(!match?"Incomplete":any?"Verified":"No safeguards selected"):
        !strcmp(ui->profile,"off")?"Off":ui->tab_custom?"Editing presets only":"Custom selected";
    panel(ui,32,264,960,55,ui->menu_choice==7);
    icon_tile(ui,ui->tab_custom?13:14,48,272,40,pale_blue,blue);
    label(ui,101,276,2,text,ui->tab_custom?"Custom Protection":"Maximum Protection");
    if(known)label(ui,886-measure(sub,1),280,1,(active&&!match)?gold:active&&any&&!ui->policy_thread?green:muted,sub);
    if(known)toggle_track(ui,908,275,active,ui->policy_thread?muted:!match?amber:any?green:blue);
    else pill(ui,854,276,116,"INVALID",pale_gold,gold);
}
static const char *console_hint(const RebootUI *ui)
{
    if(!strcmp(ui->console_state,"external"))return "Managed outside SafeOff";
    if(!strcmp(ui->console_state,"recovery"))return "Original level restored";
    if(!strcmp(ui->console_state,"unknown"))return "Cannot verify console level";
    if(!strcmp(ui->console_state,"on"))return "Console level 3 verified";
    return "Limits console output";
}
static void live_tile(RebootUI *ui,int x,int id,const char *title,const char *live,const char *sub)
{
    bool on=!strcmp(live,"on"),off=!strcmp(live,"off");
    bool pending=ui->policy_thread!=NULL;
    SDL_Color ink=pending?muted:on?green:off?muted:gold;
    panel(ui,x,330,472,108,false);
    icon_tile(ui,id,x+16,358,52,pale_blue,blue);
    label(ui,x+83,348,2,text,title);
    label(ui,x+84,387,1,muted,sub);
    const char *state=pending?"...":friendly_state(live);
    int w=measure(state,1)+32;
    pill(ui,x+454-w,349,w,state,pending?bg:on?pale_green:off?bg:pale_gold,ink);
}
static void service_card(RebootUI *ui,bool selected)
{
    bool on=!strcmp(ui->sftp_state,"on"),off=!strcmp(ui->sftp_state,"off");
    bool known=strcmp(ui->sftp_saved,"unknown")!=0;
    const char *sub=ui->sftp_thread?"Updating service...":!known?"Startup setting unknown":
        (!on&&!off)?"Service unverified":on?"File sharing is on":!strcmp(ui->sftp_saved,"on")?"Starts at boot":"File sharing is off";
    panel(ui,32,450,960,58,selected);
    icon_tile(ui,11,48,459,40,pale_blue,blue);
    label(ui,101,463,2,text,"SFTPGo");
    label(ui,887-measure(sub,1),468,1,(!off||!known||!strcmp(ui->sftp_saved,"on"))?gold:muted,sub);
    if(!known||(!on&&!off)||ui->sftp_thread){
        roundrect(ui,908,462,62,34,17,(SDL_Color){184,195,211,255});
        roundrect(ui,908+(on?32:off?4:18),466,26,26,13,white);
    }else toggle_track(ui,908,462,on,amber);
}
static const char *sd_title(const RebootUI *ui)
{
    if(ui->card_thread)return "Checking...";
    switch(ui->health.status){
        case CARD_CLEAR:return ui->health.checked?"FAT tables checked":"No warnings";
        case CARD_UNCLEAN:return "Unclean shutdown warning";
        case CARD_IO:return "I/O warning";
        case CARD_RO:return "Read-only card";
        case CARD_BUSY:return "Card busy";
        case CARD_MISMATCH:return "FAT copies differ";
        case CARD_INVALID:return "Check allocation";
        case CARD_LAYOUT:return "Unsupported layout";
        case CARD_STOPPED:return "Scan incomplete";
        case CARD_FAT_FLAG:return "FAT flag set";
        default:return "Not verified";
    }
}
static SDL_Color sd_ink(const RebootUI *ui)
{
    if(ui->card_thread)return blue;
    switch(ui->health.status){
        case CARD_CLEAR:return green;
        case CARD_IO:case CARD_RO:return red;
        case CARD_UNKNOWN:case CARD_STOPPED:return muted;
        default:return gold;
    }
}
static void sd_row(RebootUI *ui)
{
    panel(ui,32,520,960,62,ui->menu_choice==8);
    icon_tile(ui,10,48,530,42,pale_blue,blue);
    label(ui,101,536,2,text,"SD Card Health");
    SDL_Color ink=sd_ink(ui);
    const char *word=sd_title(ui);
    int x=924-measure(word,1);
    if(!ui->card_thread)icon(ui,ui->health.status==CARD_CLEAR?6:ui->health.status==CARD_UNKNOWN?7:4,x-37,536,30,ink);
    label(ui,x,540,1,ink,word);
    icon(ui,12,946,535,32,muted);
}
static void wrapped(RebootUI *ui,int x,int y,const char *s,int maxw,int maxlines,SDL_Color c)
{
    char b[192];
    for(int i=0;i<maxlines && *s;i++){
        while(*s==' ')s++;
        int n=0,width=0,space=0;
        while(s[n] && s[n]!='\n' && n<(int)sizeof(b)-4){
            int w=font_widths[0][glyph((unsigned char)s[n])];
            if(width+w>maxw)break;
            if(s[n]==' ')space=n;
            width+=w;n++;
        }
        if(s[n] && s[n]!='\n' && space>0 && s[n]!=' ')n=space;
        if(!n){if(*s)s++;continue;}
        memcpy(b,s,(size_t)n);b[n]=0;
        if(i==maxlines-1 && s[n]){
            while(n && measure(b,1)+measure("...",1)>maxw)b[--n]=0;
            strcpy(b+n,"...");
        }
        label(ui,x,y+i*29,1,c,b);
        s+=n;if(*s=='\n')s++;
    }
}
static void action_button(RebootUI *ui,int x,int y,int w,const char *word,bool selected,SDL_Color ink)
{
    panel_fill(ui,x,y,w,72,selected,selected?focus_fill:card);
    centered(ui,x,y+19,w,2,ink,word);
}
static SDL_Color confidence_ink(const char *c)
{
    if(!strcmp(c,"Confirmed"))return red;
    if(!strcmp(c,"Suspected"))return gold;
    return muted;
}
static SDL_Color confidence_fill(const char *c)
{
    if(!strcmp(c,"Confirmed"))return (SDL_Color){253,232,229,255};
    if(!strcmp(c,"Suspected"))return pale_gold;
    return pale_blue;
}
static void hero_mark(RebootUI *ui,int slot,int x,int y,int size,SDL_Color ink)
{
    SDL_Rect src={550+106*slot,72,100,100},dst={x,y,size,size};
    SDL_SetTextureColorMod(ui->icons,ink.r,ink.g,ink.b);
    SDL_RenderCopy(ui->r,ui->icons,&src,&dst);
}
static void home(RebootUI *ui)
{
    char s[160];
    SDL_RenderCopy(ui->r,ui->backdrop,NULL,NULL);
    int n=!strcmp(ui->irq_state,"on")+!strcmp(ui->console_state,"on");
    bool mismatch=strcmp(ui->irq_saved,ui->irq_state) || strcmp(ui->console_saved,ui->console_state);
    bool maximum=!strcmp(ui->profile,"maximum"),custom=is_custom(ui),off=!strcmp(ui->profile,"off");
    bool known=(maximum||custom||off) &&
        (!strcmp(ui->irq_state,"on")||!strcmp(ui->irq_state,"off")||!strcmp(ui->irq_state,"recovery")) &&
        (!strcmp(ui->console_state,"on")||!strcmp(ui->console_state,"off")||!strcmp(ui->console_state,"recovery"));
    bool ready=!mismatch && known;
    hero_mark(ui,ui->policy_thread?2:!ready?1:n?0:2,855,100,68,white);
    const char *title=ui->policy_thread?"Checking protection":!known?"Protection unverified":
        !ready?"Protection incomplete":n?"Protection active":off?"Protection off":"No safeguards enabled";
    label(ui,59,94,3,white,title);
    const char *mode=maximum?"Maximum":custom?"Custom":off?"Master off":"Profile unavailable";
    snprintf(s,sizeof(s),"%s    /    %d of 2 safeguards active",mode,n);
    label(ui,60,149,1,hero_sub,ui->policy_thread?"Checking live settings...":!known?"Live state unavailable. Review the safeguards below.":s);
    mode_segment(ui,37,false,ui->menu_choice==0);
    mode_segment(ui,521,true,ui->menu_choice==1);
    master_card(ui);
    if(ui->tab_custom){
        protection_row(ui,330,0,"IRQ Split",ui->irq_state,ui->custom_irq,ui->menu_choice==5);
        protection_row(ui,388,1,"Console Guard",ui->console_state,ui->custom_console,ui->menu_choice==6);
    }else{
        live_tile(ui,32,0,"IRQ Split",ui->irq_state,"Distributes interrupt load");
        live_tile(ui,520,1,"Console Guard",ui->console_state,console_hint(ui));
    }
    service_card(ui,ui->menu_choice==2);
    sd_row(ui);
    int unread=0;for(int j=0;j<ui->count;j++)if(!ui->incidents[j].read)unread++;
    if(unread)snprintf(s,sizeof(s),"%d unread   /   %d saved",unread,ui->count);
    else if(ui->count)snprintf(s,sizeof(s),"%d saved   /   All read",ui->count);
    else strcpy(s,"No saved reports");
    fit(ui,110,632,1,unread?gold:muted,s,320);
    if(ui->menu_choice==3)outline_round(ui,30,592,476,74,blue);
    if(ui->menu_choice==4)outline_round(ui,518,592,476,74,blue);
    const char *cs=getenv("BRICKPRO_COLLECTION_STATUS");
    const char *hint=ui->menu_choice==8?"Open for details and a read-only FAT scan.":
        ui->menu_choice==2?"Turn off file sharing when you are done.":
        ui->menu_choice==3?"Review captured incidents and boot transitions.":
        ui->menu_choice==4?"Check connections and storage before shutting down.":
        ui->tab_custom&&!custom?"Custom presets take effect when you enable Custom.":
        ui->menu_choice==7?(maximum||custom?"":"Enable this mode to apply its settings."):"";
    if(mismatch && !ui->policy_thread && !strcmp(ui->console_state,"recovery"))
        fit(ui,32,673,1,gold,"Console Guard drift. Check the active profile before reapplying.",960);
    else if(mismatch && !ui->policy_thread && !strcmp(ui->console_state,"external"))
        fit(ui,32,673,1,gold,"Console level controlled externally. Automatic changes paused.",960);
    else if(ui->error[0])fit(ui,32,673,1,gold,ui->error,960);
    else if(cs && strcmp(cs,"0"))label(ui,32,673,1,gold,"Boot report incomplete. Reopen to retry.");
    else if(mismatch)fit(ui,32,673,1,gold,"Live settings differ from the saved profile. Check both safeguards.",960);
    else if(ui->health.kernel_peak>=100 && ui->menu_choice==7){
        snprintf(s,sizeof(s),"Recent kernel log burst at last check. Peak of %u lines in one second.",ui->health.kernel_peak);
        fit(ui,32,673,1,gold,s,960);
    }
    else if(*hint)fit(ui,32,673,1,muted,hint,960);
    footer(ui,"D-PAD  Navigate",ui->menu_choice==8||ui->menu_choice==3||ui->menu_choice==4?"Open":"Select","Exit");
}
static void sd_details(RebootUI *ui)
{
    const CardResult *r=&ui->health;
    bool busy=ui->card_thread!=NULL;
    bool deep=busy?ui->card_job.result.deep:r->deep;
    bool scan=r->fat32 && !r->ro && r->status!=CARD_IO;
    SDL_Color ink=sd_ink(ui);
    heading(ui,"SD Card Health","Read-only checks   /   No automatic repairs");
    panel(ui,32,166,960,136,false);
    hero_mark(ui,3,51,184,100,ink);
    fit(ui,166,189,3,ink,sd_title(ui),792);
    const char *msg=busy?(deep?"Reading the allocation tables. B cancels the scan.":"Checking mount, FAT flags and kernel log."):
        r->status==CARD_CLEAR?(r->checked?"No issues found in the allocation tables checked.":"No warnings found in the quick check."):
        r->status==CARD_UNCLEAN?"A previous unmount was incomplete. Back up and check on PC.":
        r->status==CARD_FAT_FLAG?"A FAT flag is set. Verify the card offline on a PC.":
        r->status==CARD_IO?"An I/O warning was detected. Back up your files first.":
        r->status==CARD_RO?"The card is mounted read-only. Check it on a PC.":
        r->status==CARD_BUSY?"Card activity interrupted the check. Try again when idle.":
        r->status==CARD_LAYOUT?"This check requires a supported FAT32 layout.":
        r->status==CARD_MISMATCH||r->status==CARD_INVALID?"Inconsistent allocation data. Back up and verify on a PC.":
        "Could not complete verification. Try again when idle.";
    fit(ui,167,247,1,muted,msg,794);
    panel(ui,32,318,960,196,false);
    const char *keys[]={"Card","Kernel log","FAT status flags","Allocation tables"};
    char info[72]="Not verified";
    if(r->total && r->fat32)snprintf(info,sizeof(info),"FAT32    /    %llu GB    /    Mounted",(unsigned long long)((r->total+500000000)/1000000000));
    else if(r->mounted)strcpy(info,r->ro?"Mounted read-only":"Mounted");
    const char *values[]={info,r->unclean?"Unclean unmount":r->io?"I/O warning":r->log_ok?"No warnings in available log":"Unavailable",
        r->hard?"Hard error":r->flag?"Check recommended":!r->fat32||r->status==CARD_IO||r->status==CARD_BUSY||r->status==CARD_MISMATCH||r->status==CARD_LAYOUT||r->status==CARD_UNKNOWN?"Not verified":"No flags raised",
        r->checked?(r->mirrored?"Both copies match":"Active table checked"):r->status==CARD_MISMATCH?"Copies differ":r->status==CARD_INVALID?"Invalid entry":r->deep?"Incomplete":"Not scanned"};
    for(int i=0;i<4;i++){
        int y=331+i*46;
        if(i)rect(ui,56,y-11,912,1,border);
        label(ui,57,y,1,muted,keys[i]);
        const char *val=busy?"...":values[i];
        label(ui,966-measure(val,1),y,1,text,val);
    }
    action_button(ui,32,539,960,busy?"Checking...":scan?"Scan SD Card":"Retry quick check",!busy,busy?muted:blue);
    centered(ui,32,631,960,1,muted,scan?"Scans FAT entries and checks for mismatched copies.":"The quick check reads mount status, FAT flags and kernel warnings.");
    centered(ui,32,661,960,1,muted,"For a full filesystem check, use a PC after safe shutdown.");
    footer(ui,deep?"FAT scan":"Quick check",busy?"Wait":scan?"Scan":"Retry",busy&&deep?"Cancel":"Back");
}
/* RC4 presentation only: never consult the periodic worker to choose
 * visible text. An identical verified result produces identical pixels. */
static void power_centered_reason(RebootUI *ui,const char *reason,int y)
{
    char lines[4][180]={{0}};
    int count=0;
    const char *p=reason;
    while(*p && count<4){
        while(*p==' ')p++;
        if(!*p)break;
        int n=0,w=0,space=0;
        while(p[n] && n<175 && p[n]!='\n'){
            int gw=font_widths[0][glyph((unsigned char)p[n])];
            if(w+gw>864)break;
            if(p[n]==' ')space=n;
            w+=gw;n++;
        }
        if(p[n] && p[n]!='\n' && p[n]!=' ' && space>0)n=space;
        if(!n){p++;continue;}
        memcpy(lines[count],p,(size_t)n);lines[count][n]=0;
        p+=n;
        if(*p=='\n')p++;
        if(count==3 && *p){
            while(n && measure(lines[count],1)+measure("...",1)>864)
                lines[count][--n]=0;
            strcpy(lines[count]+n,"...");
        }
        count++;
    }
    for(int i=0;i<count;i++)
        centered(ui,80,y+i*29,864,1,text,lines[i]);
}
static void draw_power_confirmation(RebootUI *ui)
{
    bool final=ui->view==POWER_FINAL;
    bool ready=power_usable(ui);
    bool checking=!ready && (ui->power_final_pending ||
                              (!ui->power_known && ui->power_refresh_enabled));
    const char *reason=ui->power_status;
    const char *status=ready?(final?"Shut down Brick Pro?":"Ready"):
                       checking?"Checking...":"Blocked";
    SDL_Color ink=ready?green:checking?blue:gold;
    SDL_Color fill=ready?pale_green:checking?pale_blue:pale_gold;
    int slot=ready?1:checking?2:0;
    heading(ui,final?"Confirm Shutdown":"Safe Shutdown","");
    panel(ui,32,150,960,380,false);
    roundrect(ui,424,176,176,176,32,fill);
    SDL_Rect src={slot*148+2,70,144,144},dst={440,192,144,144};
    SDL_SetTextureColorMod(ui->icons,ink.r,ink.g,ink.b);
    SDL_RenderCopy(ui->r,ui->icons,&src,&dst);
    centered(ui,56,363,912,3,ready && final?text:ink,status);
    if(ready){
        /* Keep the actionable idle-service note, but no technical checklist. */
        if(strstr(reason,"idle SFTPGo"))
            reason="Idle SFTPGo will be stopped.";
        else reason=final?"":"Safety checks passed.";
    }else if(checking){
        reason=ui->power_final_pending?"Checking before shutdown.":"Checking current connections.";
    }else{
        const char *prefix="Safe Shutdown: ";
        if(!strncmp(reason,prefix,strlen(prefix)))reason+=strlen(prefix);
        if(!*reason)reason="Safety check unavailable.";
        /* Only shorten this exact known reason. Keep other diagnostic and
         * uncertain-state messages verbatim, including recovery advice. */
        if(!strcmp(reason,"USB connected or unverified. Unplug USB cable and retry."))
            reason="USB connected or unverified. Unplug the cable.";
    }
    power_centered_reason(ui,reason,414);
    action_button(ui,32,554,472,"Cancel",ui->confirm_choice==0,blue);
    action_button(ui,520,554,472,ready?(final?"Shutdown":"Power off"):checking?"Checking...":"Unavailable",
                  ready && ui->confirm_choice==1,ready?text:muted);
    footer(ui,"LEFT / RIGHT  Choose",final?"Confirm":"Select","Back");
}

int reboot_ui_draw(RebootUI *ui)
{
    const Incident *i=&ui->incidents[ui->selected];
    char s[160];
    switch(ui->view){
    case HOME:home(ui);break;
    case SD_HEALTH:sd_details(ui);break;
    case NOTICE:
        heading(ui,"New reboot report",i->classification[0]?i->classification:"Review the recorded evidence and its attribution.");
        panel(ui,32,174,960,356,false);
        icon_tile(ui,4,56,196,72,pale_gold,gold);
        label(ui,148,192,1,muted,"DETECTED AT");
        fit(ui,148,217,2,text,i->time,810);
        rect(ui,56,285,912,1,border);
        label(ui,56,300,1,muted,"CAUSE / ATTRIBUTION");
        fit(ui,56,329,2,text,i->cause,690);
        pill(ui,804,331,164,i->confidence,confidence_fill(i->confidence),confidence_ink(i->confidence));
        label(ui,56,390,1,muted,"STORAGE");
        wrapped(ui,56,419,i->storage,900,3,text);
        action_button(ui,32,554,472,"View report",ui->notice_choice==0,blue);
        action_button(ui,520,554,472,"OK",ui->notice_choice==1,text);
        if(ui->error[0])fit(ui,32,670,1,gold,ui->error,960);
        footer(ui,"LEFT / RIGHT  Choose","Confirm","Back");break;
    case HISTORY:
        heading(ui,"Reboot history","Saved evidence, newest first");
        panel(ui,32,163,960,61,false);
        snprintf(s,sizeof(s),"Lifetime reports: %u   |   Stored: %d / 10",ui->total,ui->count);
        fit(ui,52,182,1,text,s,480);
        fit(ui,552,182,1,muted,ui->last_boot,416);
        panel(ui,32,235,472,74,ui->history_boot);
        icon_tile(ui,7,46,248,48,pale_blue,blue);
        label(ui,105,254,2,text,"Boot transitions");
        panel(ui,520,235,472,74,ui->history_clear);
        icon_tile(ui,9,534,248,48,pale_gold,gold);
        label(ui,593,254,2,gold,"Clear stored reports");
        if(!ui->count){
            panel(ui,32,329,960,112,false);
            icon_tile(ui,2,52,353,64,pale_blue,blue);
            label(ui,136,347,2,text,"No incidents recorded");
            label(ui,136,381,1,muted,"Saved reports will appear here.");
        }
        for(int row=0;row<ROWS && ui->first+row<ui->count;row++){
            int j=ui->first+row,y=325+81*row;
            i=&ui->incidents[j];
            panel(ui,32,y,960,72,!ui->history_boot && !ui->history_clear && j==ui->selected);
            roundrect(ui,49,y+17,5,38,2,confidence_ink(i->confidence));
            fit(ui,70,y+4,2,text,i->time,602);
            snprintf(s,sizeof(s),"%s%s%s",i->cause,i->classification[0]?"  /  ":"",i->classification);
            fit(ui,70,y+36,1,muted,s,602);
            pill(ui,698,y+21,151,i->confidence,confidence_fill(i->confidence),confidence_ink(i->confidence));
            label(ui,869,y+23,1,i->read?muted:blue,i->read?"READ":"UNREAD");
        }
        if(ui->count && !ui->history_boot && !ui->history_clear){snprintf(s,sizeof(s),"Report %d / %d",ui->selected+1,ui->count);label(ui,32,666,1,muted,s);}
        if(ui->error[0])fit(ui,218,666,1,gold,ui->error,766);
        footer(ui,ui->history_boot || ui->history_clear?"LEFT / RIGHT  Choose    DOWN  Reports":"UP / DOWN  Move    LEFT / RIGHT  Page","Open","Back");break;
    case CLEAR_CONFIRM:
        heading(ui,"Clear reboot history","Only stored incident reports will be removed.");
        panel(ui,32,174,960,336,false);
        icon_tile(ui,9,56,198,76,pale_gold,gold);
        snprintf(s,sizeof(s),"Delete %d stored report%s?",ui->count,ui->count==1?"":"s");
        label(ui,156,207,3,text,s);
        label(ui,56,312,2,text,"Lifetime count and dedup are preserved.");
        label(ui,56,372,1,gold,"This cannot be undone from the app.");
        action_button(ui,32,554,472,"Cancel",ui->confirm_choice==0,blue);
        action_button(ui,520,554,472,"Clear",ui->confirm_choice==1,red);
        footer(ui,"LEFT / RIGHT  Choose","Confirm","Cancel");break;
    case REPORT:
        heading(ui,(ui->return_to==HISTORY && ui->history_boot)?"Boot transitions":"Incident report","Original evidence and classification");
        panel(ui,32,164,960,484,false);
        for(int row=0;row<LINES && ui->top+row<ui->lines;row++)
            label(ui,52,174+row*29,4,text,ui->report[ui->top+row]);
        snprintf(s,sizeof(s),"Line %d / %d",ui->lines?ui->top+1:0,ui->lines);
        label(ui,32,666,1,muted,s);
        footer(ui,"UP / DOWN  Scroll    LEFT / RIGHT  Page","View","Back");break;
    case EXIT_CONFIRM:
        heading(ui,"Exit application","Return to StockOS");
        panel(ui,32,174,960,336,false);
        icon_tile(ui,8,56,198,76,pale_blue,blue);
        label(ui,156,207,3,text,"Exit SafeOff?");
        label(ui,56,312,2,text,"Saved protections reapply at boot.");
        label(ui,56,372,1,muted,"The app will release its resources and stop.");
        action_button(ui,32,554,472,"Cancel",ui->confirm_choice==0,blue);
        action_button(ui,520,554,472,"Exit",ui->confirm_choice==1,text);
        footer(ui,"LEFT / RIGHT  Choose","Confirm","Cancel");break;
    case POWER_PROGRESS:{
        heading(ui,"Safe Shutdown","Do not remove the SD card.");
        static const char *steps[]={"Check active services","Stop idle SFTPGo","Record intent and sync","Remount SD read-only","Verify protected SD","Request power-off"};
        panel(ui,32,164,960,462,false);
        int done=ui->progress_step>0?ui->progress_step-1:0;
        if(done>5)done=5;
        snprintf(s,sizeof(s),"Step %d of 6",ui->progress_step>0?ui->progress_step:1);
        label(ui,56,176,2,text,s);
        roundrect(ui,56,221,912,12,6,pale_blue);
        if(done)roundrect(ui,56,221,912*done/6,12,6,blue);
        for(int j=0;j<6;j++){
            int y=250+57*j;bool completed=ui->progress_step>j+1,active=ui->progress_step==j+1;
            if(active)roundrect(ui,50,y-2,924,53,12,pale_blue);
            SDL_Color c=completed?green:active?blue:muted;
            roundrect(ui,64,y+6,32,32,16,completed?pale_green:pale_blue);
            if(completed)icon(ui,6,65,y+7,30,green);
            else{snprintf(s,sizeof(s),"%d",j+1);centered(ui,64,y+9,32,1,c,s);}
            label(ui,116,y+7,2,text,steps[j]);
            pill(ui,817,y+7,136,completed?"DONE":active?"ACTIVE":"WAIT",completed?pale_green:pale_blue,c);
        }
        wrapped(ui,32,638,ui->power_status,956,2,gold);
        rect(ui,0,704,1024,64,card);
        icon(ui,7,28,716,38,blue);
        label(ui,78,722,1,muted,"Shutdown in progress. Keep the card inserted.");
        break;}
    case POWER_CONFIRM:
    case POWER_FINAL:
        draw_power_confirmation(ui);break;

    }
    SDL_RenderPresent(ui->r);
    return 0;
}

void reboot_ui_perform_shutdown(RebootUI *ui)
{
    if(!ui->shutdown_requested || ui->simulation) return;
    ui->shutdown_requested=false;
    ui->power_refresh_enabled=false;
    ui->view=POWER_PROGRESS;
    ui->progress_step=1;
    strcpy(ui->power_status,"Checking current state...");
    reboot_ui_draw(ui);
    FILE *p=popen("/bin/sh ./safe-shutdown.sh request 2>&1","r");
    int rc=-1;
    if(p) {
        char v[180];
        char error[180]="";
        while(read_line(p,v,sizeof(v))) {
            if(!strncmp(v,"STEP ",5) && v[5]>='1' && v[5]<='6') {
                ui->progress_step=v[5]-'0';
                snprintf(ui->power_status,sizeof(ui->power_status),"%s",v+7);
            } else {
                snprintf(ui->power_status,sizeof(ui->power_status),"%s",v);
                if(!strncmp(v,"Safe Shutdown:",14) && !error[0])
                    snprintf(error,sizeof(error),"%s",v);
            }
            reboot_ui_draw(ui);
        }
        rc=pclose(p);
        if(error[0] && rc!=5*256 && rc!=6*256) {
            char final[180];
            snprintf(final,sizeof(final),"%s",ui->power_status);
            if(!strcmp(error,final)) snprintf(ui->power_status,sizeof(ui->power_status),"%s",error);
            else snprintf(ui->power_status,sizeof(ui->power_status),"%.90s | %.85s",error,final);
        }
    } else strcpy(ui->power_status,"Could not start Safe Shutdown helper.");
    if(rc==0 || rc==5*256 || rc==6*256 || (rc!=-1 && (rc & 127)!=0)) {
        /* Accepted or uncertain mount: do not return to MainUI or permit writes. */
        ui->power_locked=true;
        ui->view=POWER_PROGRESS;
    } else {
        power_invalidate(ui);
        ui->power_known=true;
        ui->power_verified_at=SDL_GetTicks();
        ui->power_next_check=ui->power_verified_at+POWER_REFRESH_MS;
        ui->power_refresh_enabled=true;
        ui->view=POWER_CONFIRM;
    }
    reboot_ui_draw(ui);
}

static int smoke_dpad_geometry(RebootUI *ui)
{
    /* No OPEN/BACK here: synthetic navigation must not touch real data. */
    int stored=ui->count,selected=ui->selected,first=ui->first;
    enum view old=ui->view;
    bool boot=ui->history_boot,clear=ui->history_clear,hc=ui->history_header_clear;
    int menu=ui->menu_choice,col=ui->home_column;
    bool tab=ui->tab_custom;
#define MOVE(k,m) do{if(!reboot_ui_key(ui,k) || ui->menu_choice!=(m))return 1;}while(0)
    ui->view=HOME;ui->menu_choice=0;ui->home_column=0;ui->tab_custom=false;
    strcpy(ui->profile,"maximum");
    MOVE(UP,0);MOVE(LEFT,0);MOVE(RIGHT,1);MOVE(RIGHT,1);
    if(!ui->tab_custom)return 1;
    MOVE(DOWN,7);MOVE(DOWN,5);MOVE(DOWN,6);MOVE(DOWN,2);
    MOVE(DOWN,8);MOVE(DOWN,4);MOVE(RIGHT,4);MOVE(LEFT,3);MOVE(UP,8);MOVE(UP,2);MOVE(UP,6);MOVE(UP,5);
    MOVE(UP,7);MOVE(UP,1);MOVE(LEFT,0);
    if(ui->tab_custom)return 1;
    MOVE(DOWN,7);MOVE(DOWN,2);MOVE(DOWN,8);MOVE(DOWN,3);MOVE(LEFT,3);MOVE(UP,8);MOVE(UP,2);MOVE(UP,7);MOVE(UP,0);
#undef MOVE
    ui->view=HISTORY;
    for(int n=0;n<=RETAINED;n++){
        ui->count=n;ui->selected=0;ui->first=0;
        ui->history_boot=true;ui->history_clear=false;ui->history_header_clear=false;
        if(!reboot_ui_key(ui,RIGHT) || !ui->history_clear || ui->history_boot || ui->selected!=0)return 1;
        if(!reboot_ui_key(ui,RIGHT) || !ui->history_clear)return 1;
        if(!reboot_ui_key(ui,UP) || !ui->history_clear)return 1;
        if(!reboot_ui_key(ui,LEFT) || !ui->history_boot || ui->history_clear)return 1;
        if(!reboot_ui_key(ui,LEFT) || !ui->history_boot)return 1;
        if(!reboot_ui_key(ui,DOWN))return 1;
        if(n==0){
            if(!ui->history_boot || !reboot_ui_key(ui,RIGHT) || !ui->history_clear ||
               !reboot_ui_key(ui,DOWN) || !ui->history_clear)return 1;
            continue;
        }
        if(ui->history_boot || ui->history_clear || ui->selected!=0)return 1;
        if(!reboot_ui_key(ui,UP) || !ui->history_boot)return 1;
        if(!reboot_ui_key(ui,RIGHT) || !ui->history_clear ||
           !reboot_ui_key(ui,DOWN) || ui->history_boot || ui->history_clear || ui->selected!=0)return 1;
        if(!reboot_ui_key(ui,UP) || !ui->history_clear)return 1;
        if(!reboot_ui_key(ui,DOWN) || ui->selected!=0 || ui->first!=0)return 1;
        if(!reboot_ui_key(ui,LEFT) || ui->selected!=0 || ui->history_boot || ui->history_clear)return 1;
        for(int i=0;i<n+1;i++){
            if(!reboot_ui_key(ui,DOWN) || ui->selected!=(i+1<n?i+1:n-1))return 1;
            if(ui->first<0 || ui->first>ui->selected || ui->selected>=ui->first+ROWS)return 1;
        }
        if(!reboot_ui_key(ui,LEFT) || ui->selected!=(n-1>ROWS?n-1-ROWS:0))return 1;
        int next=ui->selected+ROWS;
        if(!reboot_ui_key(ui,RIGHT) || ui->selected!=(next<n?next:n-1))return 1;
        while(ui->selected>0)if(!reboot_ui_key(ui,UP))return 1;
        if(!reboot_ui_key(ui,UP) || !ui->history_clear || ui->first!=0)return 1;
    }
    ui->count=stored;ui->selected=selected;ui->first=first;ui->view=old;
    ui->history_boot=boot;ui->history_clear=clear;ui->history_header_clear=hc;
    ui->menu_choice=menu;ui->home_column=col;ui->tab_custom=tab;
    puts("HISTORY_DPAD_GEOMETRY_PASS counts=0..10");
    puts("HOME_DPAD_GEOMETRY_PASS");
    return 0;
}
static int smoke_power_wait(RebootUI *ui)
{
    Uint32 start=SDL_GetTicks();
    while(ui->power_thread || ui->power_final_pending){
        if(SDL_GetTicks()-start>3000)return 1;
        SDL_Delay(10);reboot_ui_poll(ui);
    }
    return 0;
}
static int smoke_power_stable_frame(RebootUI *ui,SDL_Surface *canvas)
{
    if(reboot_ui_draw(ui))return 1;
    size_t bytes=(size_t)canvas->pitch*(size_t)canvas->h;
    unsigned char *before=malloc(bytes);
    if(!before)return 1;
    memcpy(before,canvas->pixels,bytes);
    ui->power_next_check=SDL_GetTicks();reboot_ui_poll(ui);
    int failed=!ui->power_thread || reboot_ui_draw(ui) ||
               memcmp(before,canvas->pixels,bytes)!=0;
    if(smoke_power_wait(ui) || reboot_ui_draw(ui) ||
       memcmp(before,canvas->pixels,bytes)!=0)failed=1;
    free(before);
    return failed;
}
static int smoke_power_refresh(RebootUI *ui,SDL_Surface *canvas,bool preview)
{
    ui->power_sim_ready=true;
    open_power(ui);
    if(ui->power_ready || !ui->power_thread || reboot_ui_busy(ui) || reboot_ui_draw(ui))return 1;
    if(preview && SDL_SaveBMP(canvas,"preview-power-checking.bmp"))return 1;
    if(smoke_power_wait(ui) || !power_usable(ui) || ui->confirm_choice!=0 || reboot_ui_draw(ui))return 1;
    if(preview && SDL_SaveBMP(canvas,"preview-confirm.bmp"))return 1;
    puts("POWER_INITIAL_ASYNC_READY_PASS");
    if(smoke_power_stable_frame(ui,canvas))return 1;
    puts("POWER_STABLE_READY_PIXELS_PASS");
    ui->power_sim_ready=false;
    Uint32 refresh_start=SDL_GetTicks();
    while(power_usable(ui) && SDL_GetTicks()-refresh_start<3500){
        SDL_Delay(20);reboot_ui_poll(ui);
    }
    if(smoke_power_wait(ui) || power_usable(ui) || ui->confirm_choice!=0 || reboot_ui_draw(ui))return 1;
    printf("POWER_REAL_REFRESH_TIMER_PASS elapsed_ms=%u\n",SDL_GetTicks()-refresh_start);
    if(preview && SDL_SaveBMP(canvas,"preview-power-blocked.bmp"))return 1;
    if(smoke_power_stable_frame(ui,canvas))return 1;
    puts("POWER_STABLE_BLOCKED_PIXELS_PASS");
    if(!reboot_ui_key(ui,RIGHT) || ui->confirm_choice!=0 || ui->shutdown_requested)return 1;
    ui->power_sim_ready=true;ui->power_next_check=SDL_GetTicks();reboot_ui_poll(ui);
    if(smoke_power_wait(ui) || !power_usable(ui))return 1;
    puts("POWER_LIVE_BLOCK_UNBLOCK_PASS");
    if(!reboot_ui_key(ui,RIGHT) || !reboot_ui_key(ui,OPEN) || ui->view!=POWER_FINAL ||
       ui->confirm_choice!=0 || ui->shutdown_requested || reboot_ui_draw(ui))return 1;
    if(preview && SDL_SaveBMP(canvas,"preview-power-final.bmp"))return 1;
    puts("POWER_SECOND_CONFIRM_CANCEL_DEFAULT_PASS");
    if(smoke_power_stable_frame(ui,canvas))return 1;
    puts("POWER_STABLE_FINAL_PIXELS_PASS");
    ui->power_sim_ready=false;ui->power_next_check=SDL_GetTicks();reboot_ui_poll(ui);
    if(smoke_power_wait(ui) || power_usable(ui) || ui->confirm_choice!=0 || ui->shutdown_requested)return 1;
    if(reboot_ui_draw(ui))return 1;
    if(preview && SDL_SaveBMP(canvas,"preview-power-final-blocked.bmp"))return 1;
    if(smoke_power_stable_frame(ui,canvas))return 1;
    puts("POWER_STABLE_FINAL_BLOCKED_PIXELS_PASS");
    ui->power_sim_ready=true;ui->power_next_check=SDL_GetTicks();reboot_ui_poll(ui);
    if(smoke_power_wait(ui) || !power_usable(ui) || ui->confirm_choice!=0)return 1;
    puts("POWER_MODAL_RELOCK_PASS");
    ui->power_next_check=SDL_GetTicks();reboot_ui_poll(ui);
    if(!ui->power_thread)return 1;
    ui->power_sim_ready=false;
    if(!reboot_ui_key(ui,RIGHT) || !reboot_ui_key(ui,OPEN) ||
       !ui->power_final_pending || ui->shutdown_requested || smoke_power_wait(ui) ||
       ui->shutdown_requested || power_usable(ui))return 1;
    puts("POWER_FINAL_FRESH_FAILURE_PASS");
    ui->power_sim_ready=true;ui->power_next_check=SDL_GetTicks();reboot_ui_poll(ui);
    if(smoke_power_wait(ui) || !power_usable(ui))return 1;
    if(!reboot_ui_key(ui,RIGHT) || !reboot_ui_key(ui,OPEN) || !ui->power_final_pending ||
       !reboot_ui_key(ui,BACK) || ui->view!=POWER_CONFIRM || smoke_power_wait(ui) ||
       ui->shutdown_requested || !power_usable(ui))return 1;
    puts("POWER_CANCELED_GENERATION_PASS");
    ui->power_next_check=SDL_GetTicks();reboot_ui_poll(ui);
    if(!ui->power_thread || !reboot_ui_key(ui,BACK) || ui->view!=HOME ||
       smoke_power_wait(ui) || ui->shutdown_requested)return 1;
    ui->power_next_check=SDL_GetTicks();reboot_ui_poll(ui);
    if(ui->power_thread)return 1;
    puts("POWER_NO_WORKER_OUTSIDE_VIEW_PASS");
    open_power(ui);
    if(smoke_power_wait(ui) || !power_usable(ui)){
        printf("Smoke before expiry failed: %s\n",ui->power_status);return 1;
    }
    ui->power_verified_at=SDL_GetTicks()-POWER_FRESH_MS;
    ui->power_next_check=SDL_GetTicks();reboot_ui_poll(ui);
    if(power_usable(ui) || ui->confirm_choice!=0 || smoke_power_wait(ui) || !power_usable(ui)){
        printf("Smoke expiry failed: %s choice %d ready %d now %u verified %u\n",ui->power_status,ui->confirm_choice,ui->power_ready,SDL_GetTicks(),ui->power_verified_at);
        return 1;
    }
    puts("POWER_EXPIRED_RESULT_FAIL_CLOSED_PASS");
    if(!reboot_ui_key(ui,RIGHT) || !reboot_ui_key(ui,OPEN) || ui->view!=POWER_FINAL ||
       ui->confirm_choice!=0 || !reboot_ui_key(ui,OPEN) || ui->view!=POWER_CONFIRM ||
       smoke_power_wait(ui) || ui->shutdown_requested)return 1;
    if(!reboot_ui_key(ui,RIGHT) || !reboot_ui_key(ui,OPEN) ||
       !reboot_ui_key(ui,RIGHT) || !reboot_ui_key(ui,OPEN) ||
       ui->shutdown_requested || smoke_power_wait(ui) || !ui->shutdown_requested)return 1;
    ui->shutdown_requested=false;ui->power_refresh_enabled=false;
    puts("POWER_FINAL_FRESH_SUCCESS_PASS");
    return 0;
}
int reboot_ui_smoke_menu(RebootUI *ui,SDL_Surface *canvas,bool preview)
{
    /* Exercise the real finite reader with the same shell entry points as HOME. */
    ui->view=HOME;
    strcpy(ui->irq_state,"unobserved");
    ui->next_sample=SDL_GetTicks();
    if(poll_live(ui) || !ui->live_thread || reboot_ui_busy(ui))return 1;
    if(!reboot_ui_key(ui,RIGHT))return 1;
    for(int i=0;i<500 && !SDL_AtomicGet(&ui->live_done);i++)SDL_Delay(10);
    if(!poll_live(ui) || !strcmp(ui->irq_state,"unobserved"))return 1;
    puts("LIVE_DASHBOARD_ASYNC_INPUT_AND_REFRESH_PASS");
    ui->next_sample=SDL_GetTicks();
    if(poll_live(ui) || !ui->live_thread)return 1;
    for(int i=0;i<500 && !SDL_AtomicGet(&ui->live_done);i++)SDL_Delay(10);
    if(poll_live(ui) || ui->live_thread)return 1;
    puts("LIVE_DASHBOARD_UNCHANGED_NO_REDRAW_PASS");
    ui->next_sample=SDL_GetTicks();
    if(poll_live(ui) || !ui->live_thread)return 1;
    ui->simulation=true;
    begin_policy_job(ui,MODE_MAXIMUM,false);
    for(int i=0;i<500 && !SDL_AtomicGet(&ui->live_done);i++)SDL_Delay(10);
    if(poll_live(ui) || ui->live_thread || strcmp(ui->profile,"maximum") ||
       strcmp(ui->irq_state,"on") || strcmp(ui->console_state,"on"))return 1;
    puts("LIVE_DASHBOARD_STALE_RESULT_DISCARDED_PASS");
    if(smoke_dpad_geometry(ui))return 1;
    ui->health=(CardResult){.status=CARD_CLEAR,.mounted=true,.fat32=true,.log_ok=true,.mirrored=true,.total=127998590976ULL};
    ui->view=HOME;ui->menu_choice=0;ui->home_column=0;ui->tab_custom=false;
    strcpy(ui->profile,"off");
    strcpy(ui->custom_irq,"off");strcpy(ui->custom_console,"on");
    strcpy(ui->irq_state,"off");strcpy(ui->console_state,"off");
    strcpy(ui->irq_saved,"off");strcpy(ui->console_saved,"off");
    strcpy(ui->sftp_state,"on");strcpy(ui->sftp_saved,"on");
    if(reboot_ui_draw(ui))return 1;
    if(preview && SDL_SaveBMP(canvas,"preview-home.bmp"))return 1;
    /* Browsing (A or LEFT/RIGHT) must not activate or change saved settings. */
    if(!reboot_ui_key(ui,OPEN) || strcmp(ui->profile,"off") ||
       !reboot_ui_key(ui,RIGHT) || !ui->tab_custom || !reboot_ui_key(ui,OPEN) ||
       strcmp(ui->profile,"off") || strcmp(ui->console_state,"off"))return 1;
    if(reboot_ui_draw(ui))return 1;
    if(preview && SDL_SaveBMP(canvas,"preview-custom-inactive.bmp"))return 1;
    if(!reboot_ui_key(ui,DOWN) || ui->menu_choice!=7 || !reboot_ui_key(ui,DOWN) ||
       ui->menu_choice!=5 || !reboot_ui_key(ui,OPEN) || strcmp(ui->custom_irq,"on") ||
       strcmp(ui->irq_state,"off") || strcmp(ui->profile,"off"))return 1;
    if(!reboot_ui_key(ui,OPEN) || strcmp(ui->custom_irq,"off") ||
       !reboot_ui_key(ui,UP) || ui->menu_choice!=7 || !reboot_ui_key(ui,OPEN) ||
       strcmp(ui->profile,"custom") || strcmp(ui->console_state,"on") || strcmp(ui->irq_state,"off"))return 1;
    strcpy(ui->irq_state,"recovery");
    SwitchVisual sv=child_visual("off","recovery",true,false);
    if(sv.on || !sv.known || sv.ink.r==green.r)return 1;
    sv=child_visual("off","on",true,false);
    if(sv.on || sv.ink.r==green.r)return 1;
    sv=child_visual("on","recovery",true,false);
    if(!sv.on || sv.ink.r!=amber.r)return 1;
    sv=child_visual("on","on",false,false);
    if(!sv.on || sv.ink.r==green.r)return 1;
    if(reboot_ui_draw(ui))return 1;
    if(preview && SDL_SaveBMP(canvas,"preview-custom-drift-off.bmp"))return 1;
    strcpy(ui->irq_state,"off");
    if(!reboot_ui_key(ui,UP) || ui->menu_choice!=1 ||
       !reboot_ui_key(ui,LEFT) || ui->tab_custom || strcmp(ui->profile,"custom") ||
       !reboot_ui_key(ui,OPEN) || strcmp(ui->profile,"custom") ||
       !reboot_ui_key(ui,DOWN) || ui->menu_choice!=7 ||
       !reboot_ui_key(ui,OPEN) || strcmp(ui->profile,"maximum") ||
       strcmp(ui->irq_state,"on") || strcmp(ui->custom_irq,"off"))return 1;
    if(reboot_ui_draw(ui))return 1;
    if(preview && SDL_SaveBMP(canvas,"preview-protected.bmp"))return 1;
    strcpy(ui->console_state,"recovery");
    if(reboot_ui_draw(ui))return 1;
    if(preview && SDL_SaveBMP(canvas,"preview-console-drift.bmp"))return 1;
    strcpy(ui->console_state,"external");
    if(reboot_ui_draw(ui))return 1;
    if(preview && SDL_SaveBMP(canvas,"preview-console-external.bmp"))return 1;
    strcpy(ui->console_state,"on");
    ui->health.kernel_peak=128;
    if(reboot_ui_draw(ui))return 1;
    if(preview && SDL_SaveBMP(canvas,"preview-console-burst.bmp"))return 1;
    ui->health.kernel_peak=0;
    strcpy(ui->irq_state,"recovery");
    if(reboot_ui_draw(ui))return 1;
    if(preview && SDL_SaveBMP(canvas,"preview-incomplete.bmp"))return 1;
    strcpy(ui->irq_state,"unknown");
    if(reboot_ui_draw(ui))return 1;
    if(preview && SDL_SaveBMP(canvas,"preview-unknown.bmp"))return 1;
    strcpy(ui->irq_state,"on");
    if(!reboot_ui_key(ui,UP) || !reboot_ui_key(ui,RIGHT) || !ui->tab_custom ||
       strcmp(ui->profile,"maximum") || !reboot_ui_key(ui,OPEN) ||
       strcmp(ui->profile,"maximum") || !reboot_ui_key(ui,DOWN) ||
       ui->menu_choice!=7)return 1;
    if(reboot_ui_draw(ui))return 1;
    if(preview && SDL_SaveBMP(canvas,"preview-custom-while-max.bmp"))return 1;
    if(!reboot_ui_key(ui,OPEN) || strcmp(ui->profile,"custom") ||
       strcmp(ui->irq_state,"off") || strcmp(ui->console_state,"on"))return 1;
    if(!reboot_ui_key(ui,DOWN) || ui->menu_choice!=5 ||
       !reboot_ui_key(ui,OPEN) || strcmp(ui->irq_state,"on"))return 1;
    if(reboot_ui_draw(ui))return 1;
    if(preview && SDL_SaveBMP(canvas,"preview-custom.bmp"))return 1;
    if(!reboot_ui_key(ui,UP) || ui->menu_choice!=7 || !reboot_ui_key(ui,OPEN) ||
       strcmp(ui->profile,"off") || strcmp(ui->irq_state,"off") ||
       strcmp(ui->console_state,"off") || strcmp(ui->custom_irq,"on"))return 1;
    puts("MASTER_VIEW_ONLY_TABS_PASS");
    puts("MASTER_SWITCH_MUTUAL_EXCLUSION_PASS");
    puts("CUSTOM_SAVED_OFF_SWITCH_PASS");
    puts("PROTECTION_MODE_UI_PASS");
    begin_policy_job(ui,MODE_MAXIMUM,true);
    if(!reboot_ui_busy(ui) || !reboot_ui_key(ui,BACK) || ui->view!=HOME || reboot_ui_draw(ui))return 1;
    if(preview && SDL_SaveBMP(canvas,"preview-policy-busy.bmp"))return 1;
    Uint32 policy_start=SDL_GetTicks();
    while(reboot_ui_busy(ui)){
        if(SDL_GetTicks()-policy_start>3000)return 1;
        SDL_Delay(10);reboot_ui_poll(ui);
    }
    if(strcmp(ui->profile,"maximum") || strcmp(ui->irq_state,"on") || strcmp(ui->custom_irq,"on"))return 1;
    begin_policy_job(ui,MODE_OFF,false);
    if(strcmp(ui->profile,"off") || strcmp(ui->irq_state,"off"))return 1;
    puts("PROTECTION_ASYNC_UI_PASS");
    Uint32 nav_start=SDL_GetTicks(),nav_max=0;
    for(int f=0;f<30;f++){
        Uint32 frame=SDL_GetTicks();
        const enum reboot_key moves[]={RIGHT,UP,UP,LEFT,DOWN,DOWN};
        if(!reboot_ui_key(ui,moves[f%6]) || reboot_ui_draw(ui))return 1;
        Uint32 duration=SDL_GetTicks()-frame;
        if(duration>nav_max)nav_max=duration;
    }
    printf("COBALT_SOFTWARE_NAV frames=30 elapsed_ms=%u max_ms=%u\n",SDL_GetTicks()-nav_start,nav_max);
    ui->menu_choice=2;ui->home_column=1;
    if(!reboot_ui_key(ui,OPEN) || strcmp(ui->sftp_state,"off") || strcmp(ui->sftp_saved,"off") || reboot_ui_draw(ui))return 1;
    if(preview && SDL_SaveBMP(canvas,"preview-sftp-off.bmp"))return 1;
    if(!reboot_ui_key(ui,OPEN) || strcmp(ui->sftp_state,"on") || strcmp(ui->sftp_saved,"on") || reboot_ui_draw(ui))return 1;
    if(preview && SDL_SaveBMP(canvas,"preview-sftp-on.bmp"))return 1;
    strcpy(ui->sftp_state,"unknown");
    if(!reboot_ui_key(ui,OPEN) || strcmp(ui->sftp_state,"unknown"))return 1;
    strcpy(ui->sftp_state,"on");
    begin_sftp_job(ui);
    if(!reboot_ui_busy(ui) || reboot_ui_draw(ui))return 1;
    if(preview && SDL_SaveBMP(canvas,"preview-wait.bmp"))return 1;
    if(!reboot_ui_key(ui,DOWN) || ui->menu_choice!=2 ||
       !reboot_ui_key(ui,BACK) || ui->view!=HOME ||
       !reboot_ui_key(ui,OPEN) || strcmp(ui->sftp_state,"on"))return 1;
    Uint32 start=SDL_GetTicks();
    while(reboot_ui_busy(ui)){
        if(SDL_GetTicks()-start>3000)return 1;
        SDL_Delay(10);
        reboot_ui_poll(ui);
    }
    if(strcmp(ui->sftp_state,"off") || strcmp(ui->sftp_saved,"off"))return 1;
    if(reboot_ui_draw(ui))return 1;
    if(preview && SDL_SaveBMP(canvas,"preview-stopped.bmp"))return 1;
    begin_sftp_job(ui);
    if(!reboot_ui_busy(ui) || strcmp(ui->sftp_state,"off") ||
       strcmp(ui->sftp_saved,"off") || reboot_ui_draw(ui))return 1;
    if(preview && SDL_SaveBMP(canvas,"preview-starting.bmp"))return 1;
    if(!reboot_ui_key(ui,OPEN) || !reboot_ui_key(ui,BACK) ||
       ui->view!=HOME || strcmp(ui->sftp_state,"off"))return 1;
    start=SDL_GetTicks();
    while(reboot_ui_busy(ui)){
        if(SDL_GetTicks()-start>3000)return 1;
        SDL_Delay(10);
        reboot_ui_poll(ui);
    }
    if(strcmp(ui->sftp_state,"on") || strcmp(ui->sftp_saved,"on") || reboot_ui_draw(ui))return 1;
    if(preview && SDL_SaveBMP(canvas,"preview-started.bmp"))return 1;
    puts("SFTP_ASYNC_UI_TRANSACTION_PASS");
    puts("SFTP_SWITCH_BOTH_DIRECTIONS_PASS");
    if(!reboot_ui_key(ui,DOWN) || ui->menu_choice!=8 || !reboot_ui_key(ui,OPEN) || ui->view!=SD_HEALTH)return 1;
    if(preview && (reboot_ui_draw(ui) || SDL_SaveBMP(canvas,"preview-sd-quick.bmp")))return 1;
    ui->health=(CardResult){.status=CARD_UNCLEAN,.unclean=true,.mounted=true,.fat32=true,.log_ok=true,.mirrored=true,.total=127998590976ULL};
    if(reboot_ui_draw(ui) || (preview && SDL_SaveBMP(canvas,"preview-sd-warning.bmp")))return 1;
    ui->health=(CardResult){.status=CARD_CLEAR,.mounted=true,.fat32=true,.log_ok=true,.mirrored=true,.checked=true,.deep=true,.total=127998590976ULL};
    if(reboot_ui_draw(ui) || (preview && SDL_SaveBMP(canvas,"preview-sd-tables.bmp")))return 1;
    if(preview){
        CardResult save=ui->health;
        ui->health=(CardResult){.status=CARD_UNKNOWN};
        if(reboot_ui_draw(ui)||SDL_SaveBMP(canvas,"preview-sd-unknown.bmp"))return 1;
        ui->health=(CardResult){.status=CARD_IO,.io=true,.mounted=true,.log_ok=true};
        if(reboot_ui_draw(ui)||SDL_SaveBMP(canvas,"preview-sd-io.bmp"))return 1;
        ui->health=save;
    }
    if(!reboot_ui_key(ui,BACK) || ui->view!=HOME || ui->menu_choice!=8 || reboot_ui_draw(ui))return 1;
    if(preview && SDL_SaveBMP(canvas,"preview-sd-focus.bmp"))return 1;
    puts("SD_CARD_OPEN_AND_RETURN_PASS");
    if(!reboot_ui_key(ui,DOWN) || ui->menu_choice!=4 || !reboot_ui_key(ui,LEFT) ||
       ui->menu_choice!=3 || !reboot_ui_key(ui,OPEN) || ui->view!=HISTORY || reboot_ui_draw(ui))return 1;
    if(preview && SDL_SaveBMP(canvas,"preview-history.bmp"))return 1;
    if(!ui->history_boot || !reboot_ui_key(ui,OPEN) || ui->view!=REPORT || reboot_ui_draw(ui))return 1;
    if(preview && SDL_SaveBMP(canvas,"preview-report.bmp"))return 1;
    if(!reboot_ui_key(ui,BACK) || ui->view!=HISTORY)return 1;
    unsigned lifetime=ui->total;
    int stored=ui->count;
    if(stored) {
        if(preview){
            ui->view=NOTICE;ui->selected=0;ui->notice_choice=0;
            if(reboot_ui_draw(ui) || SDL_SaveBMP(canvas,"preview-notice.bmp"))return 1;
            char path[120];
            incident_path(path,&ui->incidents[0],"report.txt");
            ui->history_boot=false;
            open_report_file(ui,path,NULL,HISTORY);
            if(ui->view!=REPORT || reboot_ui_draw(ui) || SDL_SaveBMP(canvas,"preview-incident-report.bmp"))return 1;
            ui->history_boot=true;
            ui->view=HISTORY;
        }
        if(!reboot_ui_key(ui,RIGHT) || !ui->history_clear || reboot_ui_draw(ui))return 1;
        if(preview && SDL_SaveBMP(canvas,"preview-history-clear-focus.bmp"))return 1;
        if(!reboot_ui_key(ui,OPEN) ||
           ui->view!=CLEAR_CONFIRM || ui->confirm_choice!=0 || reboot_ui_draw(ui))return 1;
        if(preview && SDL_SaveBMP(canvas,"preview-clear.bmp"))return 1;
        if(!reboot_ui_key(ui,OPEN) || ui->count!=stored || ui->view!=HISTORY)return 1;
        if(!reboot_ui_key(ui,OPEN) || !reboot_ui_key(ui,RIGHT) || !reboot_ui_key(ui,BACK) || ui->count!=stored)return 1;
        if(!reboot_ui_key(ui,OPEN) || !reboot_ui_key(ui,RIGHT) || !reboot_ui_key(ui,OPEN) ||
           ui->count || ui->total!=lifetime || ui->view!=HISTORY)return 1;
        load_history(ui);
        if(ui->count!=stored || ui->total!=lifetime)return 1;
    }
    if(!reboot_ui_key(ui,BACK) || ui->view!=HOME)return 1;
    if(!reboot_ui_key(ui,RIGHT) || ui->menu_choice!=4 || smoke_power_refresh(ui,canvas,preview))return 1;
    ui->view=POWER_PROGRESS;ui->progress_step=4;
    strcpy(ui->power_status,"Remounting SD read-only (simulation).");
    if(reboot_ui_draw(ui))return 1;
    if(preview && SDL_SaveBMP(canvas,"preview-progress.bmp"))return 1;
    ui->view=HOME;
    if(!reboot_ui_key(ui,BACK) || ui->view!=EXIT_CONFIRM || ui->confirm_choice!=0 || reboot_ui_draw(ui))return 1;
    if(preview && SDL_SaveBMP(canvas,"preview-exit.bmp"))return 1;
    if(!reboot_ui_key(ui,OPEN) || ui->exit_requested || ui->view!=HOME)return 1;
    if(!reboot_ui_key(ui,BACK) || !reboot_ui_key(ui,RIGHT) || !reboot_ui_key(ui,BACK) || ui->exit_requested || ui->view!=HOME)return 1;
    if(!reboot_ui_key(ui,BACK) || !reboot_ui_key(ui,RIGHT) || !reboot_ui_key(ui,OPEN) || !ui->exit_requested)return 1;
    ui->exit_requested=false;ui->view=HOME;
    return 0;
}
int reboot_ui_smoke(RebootUI *ui)
{
    ui->simulation=true;
    if(ui->view==HOME){
        for(int n=0;n<ui->count;n++)if(!ui->incidents[n].read)return 1;
        ui->menu_choice=3;
        return !(reboot_ui_key(ui,OPEN) && ui->view==HISTORY && reboot_ui_draw(ui)==0);
    }
    if(ui->view!=NOTICE || ui->count!=2 || ui->total!=2 || reboot_ui_draw(ui))return 1;
    if(!reboot_ui_key(ui,OPEN) || ui->view!=REPORT || !ui->incidents[0].read || ui->lines<=LINES || reboot_ui_draw(ui))return 1;
    if(!reboot_ui_key(ui,RIGHT) || ui->top==0 || !reboot_ui_key(ui,BACK) || ui->view!=HOME)return 1;
    load_history(ui);
    if(!ui->incidents[0].read || ui->incidents[1].read)return 1;
    ui->view=NOTICE;ui->selected=1;
    if(!reboot_ui_key(ui,RIGHT) || !reboot_ui_key(ui,OPEN) || ui->view!=HOME)return 1;
    ui->menu_choice=3;
    if(!reboot_ui_key(ui,OPEN) || ui->view!=HISTORY || reboot_ui_draw(ui))return 1;
    return !(ui->incidents[0].read && ui->incidents[1].read);
}
