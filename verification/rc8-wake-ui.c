/* Isolated VM only. No production callbacks or device paths are patched. */
#include "../reboot-ui.c"
static int sample(RebootUI *ui,int stale){
    ui->next_sample=SDL_GetTicks();
    poll_live(ui);
    if(!ui->live_thread)return 1;
    if(stale)ui->live_generation++;
    for(int n=0;n<1000 && ui->live_thread;n++){SDL_Delay(10);poll_live(ui);}
    if(ui->live_thread)return 2;
    for(int n=0;n<1000 && ui->policy_thread;n++){SDL_Delay(10);reboot_ui_poll(ui);}
    if(ui->policy_thread || ui->live_thread)return 3;
    return 0;
}
static int setfile(const char *path,const char *s){
    FILE *f=fopen(path,"w");if(!f)return 1;
    if(fputs(s,f)<0)return 1;
    return fclose(f);
}
static int calls(void){
    FILE *f=fopen("calls","r");if(!f)return 0;
    int count=0,ch;while((ch=fgetc(f))!=EOF)if(ch=='\n')count++;
    fclose(f);return count;
}
#define CHECK(v) do{if(!(v)){printf("FAIL line %d irq %s attempts %d\n",__LINE__,u.irq_state,calls());return 1;}}while(0)
int main(void){
    RebootUI u={0};
    const char *path="/sys/kernel/debug/suspend_stats";
    /* Refuse an actual proc/sys environment. The initramfs provides a plain test tree. */
    if(access("/tmp/safeoff-pc-only",F_OK)||access("/sys/devices",F_OK)==0||access("/mnt/SDCARD/Apps/SafeOff",F_OK)==0)return 5;
    CHECK(SDL_Init(0)==0);
    u.view=HOME;u.wake_count=0;
    CHECK(!setfile(path,"success: 0\n")&&!setfile("irq","recovery\n"));
    CHECK(!sample(&u,0) && !strcmp(u.irq_state,"recovery") && calls()==0);
    CHECK(!setfile(path,"success: 1\n") && !sample(&u,1) && calls()==0);
    CHECK(!sample(&u,0) && calls()==1 && !strcmp(u.irq_state,"on"));
    CHECK(!setfile("irq","recovery\n")&&!sample(&u,0) && calls()==1);
    puts("PASS One recovery for one new wake, stale and repeated samples rejected");
    CHECK(!setfile(path,"success: 2\n")&&!setfile("irq","external\n"));
    CHECK(!sample(&u,0)&&calls()==1&&!strcmp(u.irq_state,"external"));
    CHECK(!setfile(path,"success: 3\n")&&!setfile("irq","unknown\n"));
    CHECK(!sample(&u,0)&&calls()==1&&!strcmp(u.irq_state,"unknown"));
    CHECK(!setfile(path,"unavailable\n")&&!setfile("irq","recovery\n"));
    CHECK(!sample(&u,0)&&calls()==1);
    puts("PASS External, unknown or missing wake counter do not trigger policy");
    CHECK(!setfile("refuse","1\n")&&!setfile(path,"success: 4\n"));
    CHECK(!sample(&u,0)&&calls()==2&&!strcmp(u.irq_state,"recovery"));
    CHECK(!sample(&u,0)&&calls()==2);
    puts("PASS Refusal retains recovery state and does not retry on a timer");
    CHECK(!remove("refuse") && !setfile("irq","on\n") && !setfile("console","recovery\n"));
    CHECK(!setfile(path,"success: 5\n") && !sample(&u,1) && calls()==2);
    CHECK(!sample(&u,0) && calls()==3 && !strcmp(u.console_state,"on"));
    CHECK(!setfile("console","recovery\n") && !sample(&u,0) && calls()==3);
    CHECK(!setfile("console","external\n") && !setfile(path,"success: 6\n"));
    CHECK(!sample(&u,0) && calls()==3);
    puts("PASS Console-only drift gets one fresh wake job and ignores external state");
    SDL_Quit();return 0;
}