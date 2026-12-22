package kr.offline.hwp;

import android.app.*;
import android.os.*;
import android.content.*;
import android.content.res.Configuration;
import android.graphics.Color;
import android.net.Uri;
import android.provider.DocumentsContract;
import android.provider.OpenableColumns;
import android.provider.Settings;
import android.print.*;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.view.*;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.webkit.*;
import java.io.*;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.util.*;
import java.util.concurrent.*;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.function.Consumer;
import org.json.*;

import static kr.offline.hwp.WorkspaceServices.RECENT;

/** One Activity owns isolated document runtimes and at most two attached panes. */
public class MainActivity extends Activity {
    private static final String ORIGIN="https://appassets.androidplatform.net";
    /** Operations that never touch shared storage: status, in-memory buffers, the user-selected Termux tree and app-private recovery drafts. */
    private static final Set<String> UNGATED=new HashSet<>(Arrays.asList("status","release","abortSave","abortPdf","disconnectFolder","scan","read","saveChunk","beginDraft","finishDraft","abortDraft","listDrafts","readDraft","discardDraft","newDocument","fontList","fontRead","fontDelete","clipboardRead","clipboardWrite","beginPdfPage","finishPdfPage","finishPdf","beginClipboardImage","finishClipboardImage","historyList","beginHistory","finishHistory","readHistory","deleteHistory","clearHistory","recentList","recentAdd","recentOpen","recentRemove","recentClear"));
    private static final java.util.regex.Pattern OVERSIZE_ID=java.util.regex.Pattern.compile("^\\{\"id\":(\\d+)");
    private static JSONObject obj(Object...v)throws JSONException {JSONObject o=new JSONObject();for(int i=0;i<v.length;i+=2)o.put((String)v[i],v[i+1]);return o;}
    /** Window colour behind the WebView; matches the light and dark page backgrounds. */
    private int surface(){return (getResources().getConfiguration().uiMode&Configuration.UI_MODE_NIGHT_MASK)==Configuration.UI_MODE_NIGHT_YES?Color.rgb(20,25,34):Color.rgb(245,246,250);}
    private void barAppearance(){
        boolean dark=(getResources().getConfiguration().uiMode&Configuration.UI_MODE_NIGHT_MASK)==Configuration.UI_MODE_NIGHT_YES;
        int light=WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS|WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS;
        WindowInsetsController c=getWindow().getInsetsController();if(c!=null)c.setSystemBarsAppearance(dark?0:light,light);
        getWindow().setStatusBarColor(surface());getWindow().setNavigationBarColor(surface());
    }
    private List<File> volumeRoots()throws IOException {
        LinkedHashMap<String,File> found=new LinkedHashMap<>();File primary=Environment.getExternalStorageDirectory().getCanonicalFile();found.put(primary.getPath(),primary);
        for(File f:getExternalFilesDirs(null)){if(f==null)continue;String path=f.getCanonicalPath();int at=path.indexOf("/Android/");if(at>0){File root=new File(path.substring(0,at));if(root.isDirectory())found.put(root.getPath(),root);}}
        return new ArrayList<>(found.values());
    }
    private void sweepPdfCache(){File[] files=getCacheDir().listFiles();if(files==null)return;long now=System.currentTimeMillis();for(File f:files)if(f.isFile()&&f.getName().matches("offline-pdf-.*\\.pdf")&&now-f.lastModified()>600000)f.delete();}
    private FrameLayout root;
    private LinearLayout panes;
    private final Map<String,EditorSession> editors=new ConcurrentHashMap<>();
    private EditorSession closingEditor;
    private AlertDialog waitingRecoveryDialog;
    private boolean offerWaitingRecovery;
    private boolean waitingRecoveryBusy;
    private final Handler closeHandler=new Handler(Looper.getMainLooper());
    private static final long CLOSE_FALLBACK_MS=15_000;
    private static final String CLOSE_BUSY="닫기 확인 중이에요. 열린 확인 대화상자를 마치거나 잠시 뒤 다시 시도해 주세요.";
    private static final String RECOVERED_TITLE="복구 문서";
    private WorkspaceModel workspace;
    private WorkspaceStateStore workspaceState;
    private WorkspaceServices services;
    private WorkspaceServices.RecentDocuments recents;
    private WorkspaceRequests requests;
    private SharedPreferences pickerPreferences;
    private static final Object PICKER_COUNTER_LOCK=new Object();
    private volatile List<File> workspaceRoots=Collections.emptyList();
    private boolean legacyTests,activityResumed,arrangingPanes;
    private volatile boolean activityDestroyed;
    private String startupWarning;
    private long savedWorkspaceRevision=-1;
    private Intent deferredIncoming;
    private int skippedIncoming;
    private boolean migrationPending;
    private android.widget.ProgressBar startupProgress;
    private final ExecutorService workspaceIo=Executors.newSingleThreadExecutor();

    @Override public void onCreate(Bundle saved){
        super.onCreate(saved);
        legacyTests=BuildConfig.DEBUG&&getIntent().getBooleanExtra("legacyUiForTests",false);
        pickerPreferences=getSharedPreferences("workspace-request-codes",MODE_PRIVATE);
        requests=new WorkspaceRequests(Math.max(pickerPreferences.getInt("next",1000),saved==null?1000:saved.getInt("workspaceNextPickerCode",1000)));
        root=new FrameLayout(this);root.setBackgroundColor(surface());
        panes=new LinearLayout(this);panes.setOrientation(LinearLayout.HORIZONTAL);
        root.addView(panes,new FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT,FrameLayout.LayoutParams.MATCH_PARENT));
        root.setOnApplyWindowInsetsListener((v,insets)->{android.graphics.Insets x=insets.getInsets(WindowInsets.Type.systemBars()|WindowInsets.Type.displayCutout());v.setPadding(x.left,x.top,x.right,Math.max(x.bottom,insets.getInsets(WindowInsets.Type.ime()).bottom));return WindowInsets.CONSUMED;});
        getWindow().setDecorFitsSystemWindows(false);setContentView(root);barAppearance();
        if(Build.VERSION.SDK_INT>=33)getOnBackInvokedDispatcher().registerOnBackInvokedCallback(android.window.OnBackInvokedDispatcher.PRIORITY_DEFAULT,()->onBackPressed());
        try{
            workspaceRoots=volumeRoots();services=WorkspaceServices.acquire(getApplicationContext(),workspaceRoots);
            recents=services.recentDocuments(recentPermissions(getContentResolver()),meta->new JSONObject(new String(meta,StandardCharsets.UTF_8)).optString("uri",""));
            workspaceState=new WorkspaceStateStore(new File(getFilesDir(),"workspace-state"));
            workspace=new WorkspaceModel();
            WorkspaceModel.State savedLayout=null;
            if(!legacyTests){
                WorkspaceStateStore.Loaded loaded=workspaceState.load();
                if(loaded.status==WorkspaceStateStore.Status.OK)savedLayout=loaded.state;
                else if(loaded.status!=WorkspaceStateStore.Status.ABSENT){
                    startupWarning="이전 작업공간 배치를 읽지 못했어요. 복구 자료는 보존했어요.";
                    try{workspaceState.quarantineInvalid();}catch(IOException preserved){workspaceState=null;}
                }
            }
            migrationPending=!legacyTests;
            // Publish the migration destination before moving any legacy single-editor draft into it.
            if(savedLayout==null){
                workspace.createFirst(UUID.randomUUID());
                persistWorkspace();
                savedLayout=workspace.exportState();
            }
            final WorkspaceModel.State previousLayout=savedLayout;
            final String legacyOwner=savedLayout.primaryId;
            final boolean canMigrate=!legacyTests&&(savedWorkspaceRevision==workspace.persistentRevision()||workspace.isEmpty());
            if(legacyTests){
                retainEditor(new EditorSession(legacyOwner));
                layoutWorkspace();
            }else{
                startupProgress=new android.widget.ProgressBar(this);startupProgress.setContentDescription("복구 자료 확인 중");root.addView(startupProgress,new FrameLayout.LayoutParams(FrameLayout.LayoutParams.WRAP_CONTENT,FrameLayout.LayoutParams.WRAP_CONTENT,Gravity.CENTER));
            }
            workspaceIo.execute(()->{
                String warning=null;List<String> recoverable=Collections.emptyList();boolean known=false;
                boolean prepared=canMigrate;
                if(canMigrate)try{services.prepareLegacyOwner(legacyOwner);}catch(IOException preserved){prepared=false;warning="이전 복구 자료를 모두 옮기지 못했어요. 원본 복구 자료는 보존했어요.";}
                if(!legacyTests)try{recoverable=services.recoverableTabIds();known=true;}catch(IOException preserved){warning="일부 복구 자료를 확인하지 못했어요. 기존 자료는 보존했어요.";}
                if(prepared){
                    List<String> pending=WorkspaceModel.recover(previousLayout,recoverable,known).pendingIds();
                    try{services.migrateLegacyDraftsTo(legacyOwner,pending);}
                    catch(IOException preserved){warning="이전 복구 자료를 정리하거나 옮기지 못했어요. 원본 복구 자료는 보존했어요.";}
                }
                final String recoveryWarning=warning;final List<String> recoverableIds=recoverable;final boolean recoveryKnown=known;
                if(!legacyTests)runOnUiThread(()->completeStartup(previousLayout,recoverableIds,recoveryKnown,recoveryWarning));
                sweepPdfCache();ClipboardImageProvider.sweep(MainActivity.this);
            });
            if(!legacyTests&&saved==null)incoming(getIntent());
        }catch(Exception error){new AlertDialog.Builder(this).setMessage("작업공간을 열지 못했어요. 복구 자료는 보존했어요.").setPositiveButton("닫기",(d,w)->finish()).show();}
    }
    @Override protected void onSaveInstanceState(Bundle out){if(requests!=null)out.putInt("workspaceNextPickerCode",requests.nextPickerCode());super.onSaveInstanceState(out);}
    private void completeStartup(WorkspaceModel.State previous, List<String> recoverableIds, boolean recoveryKnown, String warning){
        if(activityDestroyed)return;
        if(warning!=null)startupWarning=warning;
        try{
            workspace=WorkspaceModel.recover(previous,recoverableIds,recoveryKnown);
            if(workspace.isEmpty())workspace.createFirst(UUID.randomUUID());
            savedWorkspaceRevision=-1;
            layoutWorkspace();
            persistWorkspace();
            migrationPending=false;
            if(startupProgress!=null){root.removeView(startupProgress);startupProgress=null;}
            for(EditorSession editor:editors.values())editor.load();
            offerWaitingRecovery=workspace.pendingCount()>0;
            offerWaitingRecoveryOnResume();
            Intent delivery=deferredIncoming;deferredIncoming=null;
            if(skippedIncoming>0){toast("함께 전달받은 문서 "+skippedIncoming+"개는 열지 않았어요.");skippedIncoming=0;}
            if(delivery!=null)incoming(delivery);
        }catch(Exception|OutOfMemoryError error){new AlertDialog.Builder(this).setMessage("편집기를 열지 못했어요. 복구 자료는 보존했어요.").setPositiveButton("닫기",(d,w)->finish()).show();}
    }
    private void retainEditor(EditorSession editor){retainEditor(editor,false);}
    private void retainEditor(EditorSession editor,boolean retryLegacy){
        editors.put(editor.tabId,editor);
        try{
            if(retryLegacy)editor.retryLegacyRecovery();
            if(!migrationPending)editor.load();
        }catch(RuntimeException|OutOfMemoryError error){editors.remove(editor.tabId,editor);editor.dispose();throw error;}
    }
    private boolean isLive(EditorSession editor){return !activityDestroyed&&!editor.destroyed&&editors.get(editor.tabId)==editor;}
    private List<File> refreshRoots()throws IOException {
        List<File> current=volumeRoots();services.refreshRoots(current);workspaceRoots=current;
        for(EditorSession editor:editors.values())editor.roots=current;
        return current;
    }
    private static WorkspaceServices.RecentPermissions recentPermissions(ContentResolver resolver){
        return new WorkspaceServices.RecentPermissions(){
            @Override public void takeRead(String uri){
                resolver.takePersistableUriPermission(Uri.parse(uri),Intent.FLAG_GRANT_READ_URI_PERMISSION);
            }
            @Override public List<WorkspaceServices.RecentGrant> persisted(){
                List<WorkspaceServices.RecentGrant> grants=new ArrayList<>();
                for(UriPermission permission:resolver.getPersistedUriPermissions()){
                    Uri uri=permission.getUri();
                    grants.add(new WorkspaceServices.RecentGrant(uri.toString(),DocumentsContract.isTreeUri(uri)));
                }
                return grants;
            }
            @Override public void releaseRead(String uri){
                resolver.releasePersistableUriPermission(Uri.parse(uri),Intent.FLAG_GRANT_READ_URI_PERMISSION);
            }
        };
    }
    private EditorSession activeEditor(){
        String active=workspace==null?null:workspace.activeId();
        return active==null?null:editors.get(active);
    }
    private JSONObject snapshot(EditorSession self)throws JSONException {
        if(legacyTests)return obj("enabled",false);
        WorkspaceModel.Document document=workspace.document(self.tabId);
        return obj("enabled",true,"selfId",self.tabId,"activeId",workspace.activeId(),"split",workspace.isSplit(),
            "title",document.title,"dirty",document.dirty,"encrypted",document.encrypted,"ready",document.ready,
            "pendingRecovery",workspace.pendingCount());
    }
    private void persistWorkspace(){
        if(legacyTests||workspaceState==null||workspace==null||workspace.persistentRevision()==savedWorkspaceRevision)return;
        if(workspace.isEmpty()&&workspace.pendingCount()>0)return;
        try{workspaceState.save(workspace);savedWorkspaceRevision=workspace.persistentRevision();}catch(IOException error){String warning="작업공간 배치를 저장하지 못했어요. 문서는 그대로예요.";EditorSession active=activeEditor();if(active!=null&&active.started)active.event("hostError",JSONObject.quote(warning));else startupWarning=warning;}
    }
    private void changed(){
        persistWorkspace();
        for(EditorSession editor:editors.values())try{editor.event("workspaceChanged",snapshot(editor));}catch(JSONException ignored){}
        showStartupWarnings();
    }
    private void showStartupWarnings(){
        EditorSession active=activeEditor();if(active==null||!isLive(active)||!active.hostReady)return;
        String warning=startupWarning;startupWarning=null;
        if(active.sessionStartupWarning!=null){warning=warning==null?active.sessionStartupWarning:warning+"\n"+active.sessionStartupWarning;active.sessionStartupWarning=null;}
        if(warning!=null)active.event("hostError",JSONObject.quote(warning));
    }
    private void broadcastEvent(String name,Object data){runOnUiThread(()->{for(EditorSession editor:editors.values())editor.event(name,data);});}
    /** Keep the neighbouring WebView attached throughout pane changes. */
    private void layoutWorkspace(){layoutWorkspace(null);}
    private void layoutWorkspace(String openedRecoveryId){
        arrangingPanes=true;
        try{
            List<String> wanted=workspace.visibleIds();
            for(String id:wanted)if(!editors.containsKey(id))try{
                retainEditor(new EditorSession(id),id.equals(openedRecoveryId));
            }catch(Exception|OutOfMemoryError unavailable){
                workspace.deferUnavailable(id);
                toast("문서를 열지 못했어요. 복구 자료는 보존했어요. 대기 복구 문서에서 다시 열거나 앱을 다시 열어 주세요.");
            }
            Set<WebView> retained=new HashSet<>();for(String id:wanted){EditorSession editor=editors.get(id);if(editor!=null&&editor.web!=null)retained.add(editor.web);}
            for(int i=panes.getChildCount()-1;i>=0;i--)if(!retained.contains(panes.getChildAt(i)))panes.removeViewAt(i);
            int position=0;
            for(String id:wanted){
                EditorSession editor=editors.get(id);if(editor==null||editor.web==null)continue;
                if(editor.web.getParent()!=panes)panes.addView(editor.web,position,new LinearLayout.LayoutParams(0,LinearLayout.LayoutParams.MATCH_PARENT,1f));
                else if(panes.indexOfChild(editor.web)!=position){panes.removeView(editor.web);panes.addView(editor.web,position,new LinearLayout.LayoutParams(0,LinearLayout.LayoutParams.MATCH_PARENT,1f));}
                position++;
                if(!editor.visible){editor.visible=true;if(activityResumed)editor.web.onResume();editor.event("resume",Boolean.TRUE);}
            }
            if(activeEditor()==null)for(String id:wanted){EditorSession available=editors.get(id);if(available!=null&&isLive(available)){workspace.setActive(id);break;}}
            EditorSession active=activeEditor();if(active!=null&&active.web!=null&&!active.web.hasFocus())active.web.requestFocus();
        }finally{arrangingPanes=false;}
    }
    private void focusSession(EditorSession editor){
        if(arrangingPanes||closingEditor!=null||!isLive(editor)||!editor.visible||workspace==null||editor.tabId.equals(workspace.activeId()))return;
        workspace.setActive(editor.tabId);if(editor.web!=null&&!editor.web.hasFocus())editor.web.requestFocus();changed();
    }
    /** Ask both live WebViews for their current source. The handle can change even when title and dirty state stay the same. */
    private void matchOpenSource(EditorSession origin,String uriKey,String id,Consumer<Boolean> result){
        if(!isLive(origin))return;
        List<EditorSession> panes=new ArrayList<>();
        for(EditorSession editor:editors.values())if(isLive(editor)&&editor.visible&&editor.web!=null)panes.add(editor);
        if(panes.isEmpty()){result.accept(false);return;}
        String script="!!(window.AndroidStudioHost&&window.AndroidStudioHost.matchesOpenSource&&window.AndroidStudioHost.matchesOpenSource("
            +JSONObject.quote(uriKey)+","+JSONObject.quote(id)+"))";
        boolean[] completed={false};
        Runnable timeout=()->{if(!completed[0]){completed[0]=true;result.accept(false);}};
        closeHandler.postDelayed(timeout,1000);
        int[] remaining={panes.size()};
        for(EditorSession editor:panes){
            ValueCallback<String> answer=value->{
                if(completed[0]||!isLive(origin))return;
                if("true".equals(value)&&isLive(editor)&&editor.visible){
                    completed[0]=true;closeHandler.removeCallbacks(timeout);
                    focusSession(editor);toast("이미 열려 있는 문서예요.");result.accept(true);
                }else if(--remaining[0]==0){closeHandler.removeCallbacks(timeout);timeout.run();}
            };
            try{editor.web.evaluateJavascript(script,answer);}catch(RuntimeException unavailable){answer.onReceiveValue(null);}
        }
    }
    private void splitWithNewEditor(EditorSession origin)throws Exception {
        UUID uuid=UUID.randomUUID();EditorSession editor=new EditorSession(uuid.toString());
        if(!workspace.splitWithNewDocument(uuid,origin.tabId)){editor.dispose();throw new IOException("화면을 나누지 못했어요.");}
        try{retainEditor(editor);}catch(RuntimeException|OutOfMemoryError error){workspace.removeConfirmed(editor.tabId);layoutWorkspace();changed();throw error;}
        layoutWorkspace();changed();
    }
    private void workspaceOperation(EditorSession origin,long request,String op,JSONObject args){
        if(!isLive(origin))return;
        try{
            if(op.equals("workspaceState")){origin.reply(request,snapshot(origin),null);showStartupWarnings();return;}
            if(legacyTests){origin.reply(request,obj("enabled",false),null);return;}
            switch(op){
                case "workspaceReady":
                    origin.hostReady=true;origin.reply(request,snapshot(origin),null);showStartupWarnings();return;
                case "workspaceFocus":focusSession(origin);break;
                case "workspaceSplit": {
                    if(closingEditor!=null)throw new IOException(CLOSE_BUSY);
                    boolean enabled=args.optBoolean("enabled",false);
                    if(enabled&&!workspace.isSplit())splitWithNewEditor(origin);
                    if(!enabled&&workspace.isSplit())requestClose(editors.get(workspace.otherId(workspace.activeId())),null);
                    break;
                }
                case "workspaceUpdate":
                    if(workspace.update(origin.tabId,args.optString("title","새 문서"),args.optBoolean("dirty",false),
                            args.optBoolean("encrypted",false),args.optBoolean("ready",false)))changed();
                    break;
                case "workspaceShowRecovery":showWaitingRecovery();break;
                case "workspaceCloseResult": {
                    String token=args.optString("token","");
                    if(args.optBoolean("unavailable",false)){offerNativeClose(origin,token);break;}
                    if(consumeCloseToken(origin,token)){
                        if(args.optBoolean("allow",false))removeConfirmed(origin);
                        else endClose(origin);
                    }
                    break;
                }
                default:throw new IOException("지원하지 않는 작업공간 요청이에요.");
            }
            if(isLive(origin))origin.reply(request,snapshot(origin),null);
        }catch(OutOfMemoryError error){origin.reply(request,null,"메모리가 부족해 새 문서를 열지 못했어요. 편집 중인 문서를 저장해 주세요.");}
        catch(Exception error){origin.reply(request,null,error.getMessage()==null?"작업공간 요청을 완료하지 못했어요.":error.getMessage());}
    }
    private void requestClose(EditorSession target,String recoveryId)throws IOException {
        if(target==null||!isLive(target))throw new IOException("문서를 다시 확인해 주세요.");
        if(closingEditor!=null||!target.nativeDialogs.isEmpty())throw new IOException(CLOSE_BUSY);
        if(recoveryId!=null&&(waitingRecoveryBusy||!workspace.isPending(recoveryId)))throw new IOException("대기 복구 문서를 다시 확인해 주세요.");
        closingEditor=target;target.replacementRecoveryId=recoveryId;
        target.web.requestFocus();
        // Ask about all existing recovery before asking Studio to save or discard the current document.
        // A later cancellation must not follow Studio's deletion of the current draft.
        try{target.io.execute(()->{
            List<String> names=recoveryNames(target.tabId,false);
            runOnUiThread(()->{
                if(!isLive(target)||closingEditor!=target)return;
                if(names!=null&&names.isEmpty()){requestStudioClose(target);return;}
                AlertDialog dialog=new AlertDialog.Builder(this).setTitle("문서 닫기")
                    .setMessage(recoveryNotice(names)+" 계속할까요?")
                    .setNegativeButton("취소",(d,w)->endClose(target))
                    .setPositiveButton("계속",(d,w)->requestStudioClose(target)).create();
                target.nativeDialogs.add(dialog);
                dialog.setOnCancelListener(d->endClose(target));
                dialog.setOnDismissListener(d->target.nativeDialogs.remove(dialog));
                focusCancel(dialog);dialog.show();
            });
        });}catch(RejectedExecutionException closing){endClose(target);throw new IOException(CLOSE_BUSY);}
    }
    private void requestStudioClose(EditorSession target){
        if(!isLive(target)||closingEditor!=target)return;
        String token=requests.requestClose(target.tabId,target.sessionId);target.pendingCloseToken=token;
        // Revoke the JS token before offering a native fallback. A late Core answer cannot answer that dialog.
        closeHandler.postDelayed(()->offerNativeClose(target,token),CLOSE_FALLBACK_MS);
        String quoted=JSONObject.quote(token);
        String script="(function(){var token="+quoted+";function answer(allow,unavailable){window.OfflineNative.postMessage(JSON.stringify({id:0,op:'workspaceCloseResult',args:{token:token,allow:allow===true,unavailable:unavailable===true}}));}try{if(document.querySelector('dialog[open], .modal-overlay'))return 'dialog';"
            +"if("+(!target.closeFallbackRequired)+"&&typeof window.AndroidWorkspaceCloseRequest==='function'){Promise.resolve(window.AndroidWorkspaceCloseRequest(token)).catch(function(){answer(false,true);});return 'workspace';}"
            +"var core=window.rhwpStudio&&window.rhwpStudio.android;if(core&&typeof core.confirmClose==='function'){Promise.resolve().then(function(){return core.confirmClose();}).then(function(allow){answer(allow,false);},function(){answer(false,true);});return 'core';}"
            +"}catch(error){}return 'unavailable';})()";
        try{target.web.evaluateJavascript(script,value->{
            if(!checkCloseToken(target,token))return;
            if("\"dialog\"".equals(value)){if(consumeCloseToken(target,token)){endClose(target);showCloseError(new IOException(CLOSE_BUSY));}}
            else if(!"\"workspace\"".equals(value)&&!"\"core\"".equals(value))offerNativeClose(target,token);
        });}
        catch(RuntimeException unavailable){offerNativeClose(target,token);}
    }
    /** Probe before fallback: a responsive Core/host dialog must never acquire a stacked native close prompt. */
    private void offerNativeClose(EditorSession target,String token){
        if(!checkCloseToken(target,token))return;
        if(!activityResumed||!target.nativeDialogs.isEmpty()){closeHandler.postDelayed(()->offerNativeClose(target,token),CLOSE_FALLBACK_MS);return;}
        final long probe=++target.closeProbe;
        Runnable unresponsive=()->{if(target.closeProbe==probe&&checkCloseToken(target,token)){if(activityResumed)showNativeClose(target,token);else closeHandler.postDelayed(()->offerNativeClose(target,token),CLOSE_FALLBACK_MS);}};
        closeHandler.postDelayed(unresponsive,2500);
        try{target.web.evaluateJavascript("(function(){return document.querySelector('dialog[open], .modal-overlay')?'dialog':'clear';})()",value->{
            if(target.closeProbe!=probe||!checkCloseToken(target,token))return;
            target.closeProbe++;
            if("\"dialog\"".equals(value))closeHandler.postDelayed(()->offerNativeClose(target,token),CLOSE_FALLBACK_MS);
            else showNativeClose(target,token);
        });}catch(RuntimeException unavailable){unresponsive.run();}
    }
    /** No cached ready/dirty flag authorizes this close: the user gives fresh, explicit consent for the same instance. */
    private void showNativeClose(EditorSession target,String token){
        if(!checkCloseToken(target,token))return;
        if(!activityResumed){closeHandler.postDelayed(()->offerNativeClose(target,token),CLOSE_FALLBACK_MS);return;}
        if(!target.nativeDialogs.isEmpty()){closeHandler.postDelayed(()->offerNativeClose(target,token),CLOSE_FALLBACK_MS);return;}
        if(!consumeCloseToken(target,token))return;
        target.closeFallbackRequired=true;target.closeProbe++;
        AlertDialog dialog=new AlertDialog.Builder(this).setTitle("문서 닫기")
            .setMessage("편집기의 응답을 확인하지 못했어요. 문서를 닫으면 저장하지 않은 변경사항과 이 칸의 복구 자료가 지워져요. 문서를 닫을까요?")
            .setNegativeButton("취소",(d,w)->endClose(target))
            .setPositiveButton("문서 닫기",(d,w)->removeConfirmed(target)).create();
        target.nativeDialogs.add(dialog);
        dialog.setOnCancelListener(d->endClose(target));
        dialog.setOnDismissListener(d->target.nativeDialogs.remove(dialog));
        focusCancel(dialog);dialog.show();
    }
    private boolean checkCloseToken(EditorSession target,String token){
        if(!matchesCloseToken(target,token))return false;
        if(requests.isPendingClose(target.sessionId,token))return true;
        expireClose(target);return false;
    }
    private boolean consumeCloseToken(EditorSession target,String token){
        if(!matchesCloseToken(target,token))return false;
        if(!target.tabId.equals(requests.consumeClose(target.sessionId,token))){expireClose(target);return false;}
        target.pendingCloseToken=null;return true;
    }
    private boolean matchesCloseToken(EditorSession target,String token){
        return closingEditor==target&&isLive(target)&&token.equals(target.pendingCloseToken);
    }
    private void expireClose(EditorSession target){
        endClose(target);
        toast("닫기 확인 시간이 지났어요. 확인 대화상자를 마친 뒤 다시 닫아 주세요.");
    }
    private static void focusCancel(AlertDialog dialog){
        dialog.setOnShowListener(d->{dialog.getButton(AlertDialog.BUTTON_NEGATIVE).setFocusableInTouchMode(true);dialog.getButton(AlertDialog.BUTTON_NEGATIVE).requestFocus();});
    }
    private void endClose(EditorSession target){
        if(closingEditor!=target)return;
        if(target.pendingCloseToken!=null)requests.consumeClose(target.sessionId,target.pendingCloseToken);
        target.pendingCloseToken=null;target.replacementRecoveryId=null;closingEditor=null;
        EditorSession active=activeEditor();if(active!=null&&active.web!=null)active.web.requestFocus();
    }
    private void removeConfirmed(EditorSession editor){
        if(!isLive(editor)||closingEditor!=editor)return;
        String recoveryId=editor.replacementRecoveryId;
        if(recoveryId==null)workspace.removeConfirmed(editor.tabId);
        else if(!workspace.replaceConfirmed(editor.tabId,recoveryId)){
            endClose(editor);toast("대기 복구 문서를 다시 확인해 주세요.");return;
        }
        closingEditor=null;editors.remove(editor.tabId);editor.dispose(true);
        if(recoveryId==null&&workspace.isEmpty()){persistWorkspace();finish();return;}
        if(recoveryId==null){layoutWorkspace();changed();}
        else layoutOpenedRecovery(recoveryId);
    }
    private List<String> recoveryNames(String tabId,boolean keepExpired){try{return keepExpired?services.tabRecoveryNames(tabId,true):services.tabRecoveryNames(tabId);}catch(IOException|RuntimeException unreadable){return null;}}
    static String recoveryNotice(List<String> names){
        if(names==null)return "이 칸의 복구 자료도 함께 지워져요.";
        if(names.isEmpty())return "";
        StringBuilder list=new StringBuilder();
        for(int i=0;i<Math.min(3,names.size());i++){
            String name=names.get(i)==null?"":names.get(i).trim();if(name.isEmpty())name="이름 없는 문서";
            if(name.length()>40)name=name.substring(0,40)+"…";
            if(list.length()>0)list.append(", ");list.append(name);
        }
        if(names.size()>3)list.append(" 외 ").append(names.size()-3).append("개");
        return "이 칸에 저장하지 않은 복구 자료 "+names.size()+"개("+list+")도 함께 지워져요.";
    }
    private void toast(String message){android.widget.Toast.makeText(this,message,android.widget.Toast.LENGTH_LONG).show();}
    private void offerWaitingRecoveryOnResume(){
        if(activityResumed&&offerWaitingRecovery){
            offerWaitingRecovery=false;
            showWaitingRecovery();
        }
    }
    private void showWaitingRecovery(){
        List<String> ids=workspace.pendingIds();
        if(ids.isEmpty()||waitingRecoveryBusy||waitingRecoveryDialog!=null)return;
        waitingRecoveryBusy=true;
        workspaceIo.execute(()->{
            String[] labels=new String[ids.size()];
            for(int i=0;i<ids.size();i++){
                List<String> names=recoveryNames(ids.get(i),true);
                String name=names==null||names.isEmpty()?"":WorkspaceModel.sanitize(names.get(0));
                labels[i]=name.isEmpty()?"복구 문서 "+(i+1):name+(names.size()>1?" 외 "+(names.size()-1)+"개":"");
            }
            runOnUiThread(()->{
                waitingRecoveryBusy=false;
                if(activityDestroyed||isFinishing())return;
                if(!activityResumed){offerWaitingRecovery=true;return;}
                if(!ids.equals(workspace.pendingIds())){showWaitingRecovery();return;}
                int[] selected={-1};
                AlertDialog dialog=new AlertDialog.Builder(this).setTitle("복구할 문서가 "+ids.size()+"개 더 있어요")
                    .setSingleChoiceItems(labels,-1,(d,w)->{selected[0]=w;((AlertDialog)d).getButton(AlertDialog.BUTTON_POSITIVE).setEnabled(true);})
                    .setPositiveButton("열기",(d,w)->{
                        waitingRecoveryDialog=null;
                        if(selected[0]>=0)openWaitingRecovery(ids.get(selected[0]));
                    })
                    .setNeutralButton("모두 버리기",(d,w)->confirmDiscardWaiting(ids))
                    .setNegativeButton("나중에",(d,w)->{}).create();
                trackRecoveryDialog(dialog);
                dialog.getButton(AlertDialog.BUTTON_POSITIVE).setEnabled(false);
            });
        });
    }
    private void openWaitingRecovery(String id){
        if(workspace.openPendingInEmptyWorkspace(id)){layoutOpenedRecovery(id);return;}
        try{requestClose(activeEditor(),id);}catch(IOException error){showCloseError(error);}
    }
    private void layoutOpenedRecovery(String recoveryId){
        layoutWorkspace(recoveryId);
        if(workspace.isEmpty()){
            try{
                UUID uuid=UUID.randomUUID();
                EditorSession blank=new EditorSession(uuid.toString());
                workspace.createFirst(uuid);
                try{retainEditor(blank);}catch(RuntimeException|OutOfMemoryError error){workspace.removeConfirmed(blank.tabId);throw error;}
                layoutWorkspace();
            }catch(Exception|OutOfMemoryError unavailable){toast("빈 새 문서도 열지 못했어요.");}
            closeHandler.post(this::showWaitingRecovery);
        }
        changed();
    }
    private void trackRecoveryDialog(AlertDialog dialog){
        waitingRecoveryDialog=dialog;
        dialog.setOnDismissListener(d->{if(waitingRecoveryDialog==dialog)waitingRecoveryDialog=null;});
        focusCancel(dialog);dialog.show();
    }
    private void confirmDiscardWaiting(List<String> ids){
        AlertDialog dialog=new AlertDialog.Builder(this).setTitle("대기 복구 문서 버리기")
            .setMessage("대기 중인 복구 문서의 자료를 모두 지울까요?")
            .setNegativeButton("취소",(d,w)->{})
            .setPositiveButton("모두 버리기",(d,w)->discardWaiting(ids)).create();
        trackRecoveryDialog(dialog);
    }
    private void discardWaiting(List<String> ids){
        if(waitingRecoveryBusy||closingEditor!=null){toast(CLOSE_BUSY);return;}
        List<String> confirmed=new ArrayList<>(ids);confirmed.retainAll(workspace.pendingIds());
        waitingRecoveryBusy=true;
        workspaceIo.execute(()->{
            List<String> discarded=new ArrayList<>();
            for(String id:confirmed)try{
                services.discardTabRecovery(id);
                if(!services.hasRecoverableTab(id))discarded.add(id);
            }catch(IOException|RuntimeException kept){/* leave the owner in the waiting list */}
            runOnUiThread(()->{
                waitingRecoveryBusy=false;
                if(activityDestroyed)return;
                for(String id:discarded)workspace.removePending(id);
                changed();
                if(discarded.size()!=confirmed.size())toast("일부 복구 자료를 지우지 못했어요.");
            });
        });
    }
    private void rendererGone(EditorSession editor){
        if(!isLive(editor))return;
        if(closingEditor==editor)closingEditor=null;
        editors.remove(editor.tabId);editor.dispose();
        if(legacyTests){finish();return;}
        workspace.update(editor.tabId,RECOVERED_TITLE,false,false,false);
        layoutWorkspace();
        changed();
    }
    private void launchPicker(EditorSession owner,Intent intent,int localCode){
        if(!isLive(owner))throw new IllegalStateException("문서가 닫혔어요.");
        final int requestCode;
        synchronized(PICKER_COUNTER_LOCK){
            requests.raiseNextPickerCodeTo(pickerPreferences.getInt("next",1000));
            requestCode=requests.registerPicker(owner.tabId,owner.sessionId,localCode);
            if(!pickerPreferences.edit().putInt("next",requests.nextPickerCode()).commit()){requests.consumePicker(requestCode);throw new IllegalStateException("파일 선택 요청을 안전하게 저장하지 못했어요. 잠시 뒤 다시 시도해 주세요.");}
        }
        try{startActivityForResult(intent,requestCode);}catch(RuntimeException error){requests.consumePicker(requestCode);throw error;}
    }
    @Override protected void onActivityResult(int request,int result,Intent data){
        super.onActivityResult(request,result,data);if(requests==null)return;
        WorkspaceRequests.Picker route=requests.consumePicker(request);if(route==null)return;
        EditorSession owner=editors.get(route.tabId);if(owner==null||!owner.sessionId.equals(route.sessionId)||!isLive(owner))return;
        owner.pickerResult(route.localCode,result,data);
    }
    private void incoming(Intent intent){
        if(intent==null||!HostIntents.acceptableIncomingAction(intent.getAction()))return;
        if(intent.getData()==null&&!(intent.getParcelableExtra(Intent.EXTRA_STREAM) instanceof Uri))return;
        if(migrationPending){if(deferredIncoming!=null)skippedIncoming++;deferredIncoming=intent;return;}
        if(workspace==null){toast("전달받은 문서를 열지 못했어요.");return;}
        try{
            EditorSession owner=activeEditor();
            if(owner==null&&!isFinishing()){
                if(workspace.isEmpty())workspace.createFirst(UUID.randomUUID());
                layoutWorkspace();changed();owner=activeEditor();
            }
            if(owner==null)throw new IOException("전달받은 문서를 열지 못했어요.");
            if(closingEditor==owner){toast("문서를 닫는 중이라 전달받은 파일을 열지 않았어요.");return;}
            owner.handleIncoming(intent);
        }catch(Exception|OutOfMemoryError error){toast(error.getMessage()==null?"전달받은 문서를 열지 못했어요.":error.getMessage());}
    }
    @Override protected void onNewIntent(Intent intent){super.onNewIntent(intent);setIntent(intent);if(!legacyTests)incoming(intent);}
    @Override public void onConfigurationChanged(Configuration config){
        super.onConfigurationChanged(config);for(EditorSession editor:editors.values())if(editor.web!=null){editor.web.getSettings().setTextZoom(Math.round(config.fontScale*100));editor.web.setBackgroundColor(surface());}
        if(root!=null)root.setBackgroundColor(surface());barAppearance();
    }
    @Override protected void onResume(){super.onResume();activityResumed=true;for(EditorSession editor:editors.values()){if(editor.visible&&editor.web!=null)editor.web.onResume();editor.event("resume",Boolean.TRUE);}offerWaitingRecoveryOnResume();}
    @Override protected void onPause(){activityResumed=false;for(EditorSession editor:editors.values()){editor.event("pause",Boolean.TRUE);editor.pauseWebUnlessPrinting();}super.onPause();}
    @Override public boolean dispatchKeyEvent(KeyEvent event){EditorSession active=closingEditor!=null?closingEditor:activeEditor();boolean editing=active!=null&&active.web!=null&&active.visible;if(editing&&event.getKeyCode()!=KeyEvent.KEYCODE_BACK&&!active.web.hasFocus())active.web.requestFocus();
        boolean handled=super.dispatchKeyEvent(event);
        // An arrow key the page did not use (caret already at an edge, IME composing) would otherwise let Android move focus out of the
        // editor to another view. Documents keep the arrows: the page decides, and an unused arrow is dropped rather than moving focus.
        if(!handled&&editing&&isArrowKey(event.getKeyCode()))return true;
        return handled;}
    static boolean isArrowKey(int code){return code==KeyEvent.KEYCODE_DPAD_UP||code==KeyEvent.KEYCODE_DPAD_DOWN||code==KeyEvent.KEYCODE_DPAD_LEFT||code==KeyEvent.KEYCODE_DPAD_RIGHT;}
    @Override public void onBackPressed(){
        if(workspace==null||migrationPending){finish();return;}
        EditorSession active=closingEditor!=null?closingEditor:activeEditor();
        if(legacyTests){if(active!=null&&active.web!=null&&active.started)active.web.evaluateJavascript("(function(){if(typeof window.AppBack==='function'){window.AppBack();return true;}return false;})()",value->{if(!"true".equals(value))MainActivity.super.onBackPressed();});else super.onBackPressed();return;}
        if(active==null){finish();return;}
        final long attempt=++active.backAttempt;
        Runnable close=()->{if(isLive(active)&&active.backAttempt==attempt){active.backAttempt++;try{requestClose(active,null);}catch(Exception error){showCloseError(error);}}};
        closeHandler.postDelayed(close,2500);
        try{active.web.evaluateJavascript("(function(){try{if(document.querySelector('dialog[open], .modal-overlay, .context-menu, #menu-bar .menu-item.open, .tb-split.open')&&typeof window.AppBack==='function'){window.AppBack();return true;}}catch(error){}return false;})()",value->{if(!isLive(active)||active.backAttempt!=attempt)return;if("true".equals(value))active.backAttempt++;else close.run();});}
        catch(RuntimeException unavailable){close.run();}
    }
    private void showCloseError(Exception error){android.widget.Toast.makeText(this,error.getMessage()==null?CLOSE_BUSY:error.getMessage(),android.widget.Toast.LENGTH_LONG).show();}
    @Override protected void onDestroy(){
        activityDestroyed=true;closeHandler.removeCallbacksAndMessages(null);
        if(waitingRecoveryDialog!=null)waitingRecoveryDialog.cancel();
        for(EditorSession editor:editors.values())editor.dispose();editors.clear();workspaceIo.shutdown();super.onDestroy();
    }

    /** Each visible pane owns its WebView and its handles. */
    private final class EditorSession {
    final String tabId,sessionId=UUID.randomUUID().toString();
    String sessionStartupWarning; boolean visible,loaded,hostReady;
    private String replacementRecoveryId;
    private long backAttempt,closeProbe;
    private String pendingCloseToken;
    private boolean closeFallbackRequired;
    private final Set<AlertDialog> nativeDialogs=new HashSet<>();
    private WebView web;
    private final ExecutorService io=Executors.newSingleThreadExecutor();
    /** A scan can take minutes (provider calls, large storage). It runs on its own thread so status, read, save, connect and abort never queue behind it. */
    private final ExecutorService scanner=Executors.newSingleThreadExecutor();
    private final Map<String,File> documents=new ConcurrentHashMap<>();
    /** Unsaved documents receive native-issued identities; they can only create a new file. */
    private final NativeHandleRegistry<String> newDocuments=new NativeHandleRegistry<>("new:");
    private final class SelectedFile {Uri uri;String name,format,mime,sha;long size;List<String> candidates=Collections.emptyList();}
    /** SAF source handles are opaque and read-only; no content URI crosses the bridge. */
    private final NativeHandleRegistry<SelectedFile> selectedFiles=new NativeHandleRegistry<>("saf:");
    /** Editor IO thread owns the newest undelivered URI. Document handles have session lifetime. */
    private Uri pendingOpen;
    private int skippedOpenRequests;
    private final Map<String,byte[]> blobs=new ConcurrentHashMap<>();
    private final Map<String,Long> blobTimes=new ConcurrentHashMap<>();
    /** A reply the page gave up waiting for (its timeout) would otherwise leave its buffer reserved forever. */
    private void purgeBlobs(){long now=System.currentTimeMillis();for(Map.Entry<String,Long> e:blobTimes.entrySet())if(now-e.getValue()>120000){blobs.remove(e.getKey());blobTimes.remove(e.getKey());}}
    private void putBlob(String token,byte[] data){blobs.put(token,data);blobTimes.put(token,System.currentTimeMillis());}
    /** Each scan owns its stop flag, so cancelling an abandoned scan can never cancel the next one. */
    private volatile AtomicBoolean scanStop=new AtomicBoolean();
    /** Documents any one scan reports, and the share of it linked Termux folders may use (they are scanned first, so a full device cannot hide them). */
    private static final int SCAN_LIMIT=10000,LINKED_SHARE=5000;
    private volatile FileStore store;
    private TermuxFolders termux;
    private long folderPickerRequest=-1;
    private long fontPickerRequest=-1;
    private long fontFolderRequest=-1;
    private long filePickerRequest=-1;
    private String filePickerKind="document";
    private JSONArray filePickerFormats;
    private FontStore fonts;
    private volatile List<File> roots;
    private boolean started=false;
    private volatile boolean destroyed=false;
    private RasterPdf pdf; private File pdfStage; private String pdfTarget; private int pdfCount,pdfIndex; private long pdfTouched;
    private volatile RasterPrintAdapter printAdapter;
    private final NativeSessions<Upload> sessions=new NativeSessions<>();
    /** Encrypted private state (document history, recent documents). Created on first use; unavailable means every state op fails visibly, never a plaintext fallback. */
    private DraftStore drafts;
    private final class Upload extends NativeSessions.Session {final long started=System.currentTimeMillis();String target,sha;boolean replace,backup,overwrite;boolean studio;int seq,length,width,height;Map<String,String> info;ByteArrayOutputStream out=new ByteArrayOutputStream();}

    EditorSession(String tabId)throws IOException {
        this.tabId=tabId;
        termux=new TermuxFolders(MainActivity.this);fonts=services.fonts();store=services.files();roots=workspaceRoots;
        try{
        try{drafts=legacyTests?services.legacyDraftStore():services.draftStoreFor(tabId);}catch(IOException preserved){drafts=null;sessionStartupWarning="이 문서의 복구 저장소를 열지 못했어요. 편집과 파일 저장은 계속할 수 있어요. 기존 복구 자료는 보존했어요.";}
        web=new WebView(MainActivity.this);
        web.setBackgroundColor(surface());
        WebSettings s=web.getSettings();s.setJavaScriptEnabled(true);s.setDomStorageEnabled(true);s.setTextZoom(Math.round(getResources().getConfiguration().fontScale*100));
        s.setAllowFileAccess(false);s.setAllowContentAccess(false);s.setAllowFileAccessFromFileURLs(false);s.setAllowUniversalAccessFromFileURLs(false);
        s.setBlockNetworkLoads(true);s.setMixedContentMode(WebSettings.MIXED_CONTENT_NEVER_ALLOW);
        // No external URLs are ever loaded; disable remote URL checks for this local-only view.
        s.setSafeBrowsingEnabled(false);s.setGeolocationEnabled(false);s.setDatabaseEnabled(false);
        s.setJavaScriptCanOpenWindowsAutomatically(false);s.setSupportMultipleWindows(false);s.setMediaPlaybackRequiresUserGesture(true);
        s.setCacheMode(WebSettings.LOAD_NO_CACHE);s.setSupportZoom(false);s.setBuiltInZoomControls(false);s.setSaveFormData(false);
        CookieManager.getInstance().setAcceptCookie(false);CookieManager.getInstance().setAcceptThirdPartyCookies(web,false);
        WebView.setWebContentsDebuggingEnabled((getApplicationInfo().flags&android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE)!=0);
        web.setWebViewClient(new WebViewClient(){
            @Override public boolean shouldOverrideUrlLoading(WebView view,WebResourceRequest request){return true;}
            @Override public WebResourceResponse shouldInterceptRequest(WebView view,WebResourceRequest request){return intercept(request.getUrl(),request.getMethod());}
            @Override public void onPageFinished(WebView view,String url){if(!isLive(EditorSession.this)||view!=web)return;if(url.equals(ORIGIN+"/index.html")||url.equals(ORIGIN+"/studio/index.html")){started=true;hostReady=hostReady||legacyTests;event("resume",Boolean.TRUE);showStartupWarnings();if(!visible||!activityResumed)pauseWebUnlessPrinting();}}
            @Override public void onReceivedSslError(WebView view,android.webkit.SslErrorHandler handler,android.net.http.SslError error){handler.cancel();}
            @Override public boolean onRenderProcessGone(WebView view,android.webkit.RenderProcessGoneDetail detail){rendererGone(EditorSession.this);return true;}
        });
        web.setWebChromeClient(new WebChromeClient(){
            @Override public void onPermissionRequest(PermissionRequest request){request.deny();}
            @Override public boolean onShowFileChooser(WebView view,ValueCallback<Uri[]> callback,FileChooserParams params){callback.onReceiveValue(null);return true;}
            @Override public void onGeolocationPermissionsShowPrompt(String origin,GeolocationPermissions.Callback callback){callback.invoke(origin,false,false);}
            @Override public boolean onJsAlert(WebView view,String url,String message,JsResult result){if(!isLive(EditorSession.this)){result.cancel();return true;}if(!url.startsWith(ORIGIN+"/"))return false;showNativeDialog(new AlertDialog.Builder(MainActivity.this).setTitle("hwpxxx").setMessage(clip(message,8000)).setPositiveButton("확인",(dialog,which)->result.confirm()).setOnCancelListener(dialog->result.cancel()));return true;}
            @Override public boolean onJsConfirm(WebView view,String url,String message,JsResult result){if(!isLive(EditorSession.this)){result.cancel();return true;}if(!url.startsWith(ORIGIN+"/"))return false;showNativeDialog(new AlertDialog.Builder(MainActivity.this).setTitle("hwpxxx").setMessage(clip(message,8000)).setPositiveButton("확인",(dialog,which)->result.confirm()).setNegativeButton("취소",(dialog,which)->result.cancel()).setOnCancelListener(dialog->result.cancel()));return true;}
            @Override public boolean onJsPrompt(WebView view,String url,String message,String value,JsPromptResult result){if(!isLive(EditorSession.this)){result.cancel();return true;}if(!url.startsWith(ORIGIN+"/"))return false;android.widget.EditText input=new android.widget.EditText(MainActivity.this);input.setText(clip(value,1000));input.setSingleLine(true);showNativeDialog(new AlertDialog.Builder(MainActivity.this).setTitle("hwpxxx").setMessage(clip(message,8000)).setView(input).setPositiveButton("확인",(dialog,which)->result.confirm(input.getText().toString())).setNegativeButton("취소",(dialog,which)->result.cancel()).setOnCancelListener(dialog->result.cancel()));return true;}
        });
        web.setDownloadListener((url,ua,cd,mime,len)->{});
        web.addJavascriptInterface(new Bridge(),"OfflineNative");
        web.setOnTouchListener((v,event)->{if(event.getActionMasked()==MotionEvent.ACTION_DOWN)focusSession(EditorSession.this);return false;});
        web.setOnFocusChangeListener((v,focused)->{if(focused)focusSession(EditorSession.this);});
        }catch(RuntimeException|OutOfMemoryError error){dispose();throw error;}
    }
    private void showNativeDialog(AlertDialog.Builder builder){
        AlertDialog dialog=builder.create();nativeDialogs.add(dialog);dialog.setOnDismissListener(ignored->nativeDialogs.remove(dialog));dialog.show();
    }
    // The print UI covers the Activity while its adapter still requests pages from this WebView.
    private void retryLegacyRecovery(){
        io.execute(()->{
            if(destroyed)return;
            try{services.retryLegacyForOpenedTab(tabId);}
            catch(IOException preserved){
                runOnUiThread(()->{
                    if(isLive(this)){sessionStartupWarning="이전 복구 자료를 옮기지 못했어요. 원본은 보존했어요.";showStartupWarnings();}
                });
            }
        });
    }
    private void pauseWebUnlessPrinting(){if(web!=null&&printAdapter==null)web.onPause();}
    private void load(){if(destroyed||loaded||web==null)return;loaded=true;web.loadUrl(ORIGIN+(legacyTests?"/index.html":"/studio/index.html"));}
    private WebResourceResponse blocked(){return new WebResourceResponse("text/plain","UTF-8",403,"Blocked",Collections.singletonMap("Cache-Control","no-store"),new ByteArrayInputStream(new byte[0]));}
    private WebResourceResponse intercept(Uri uri,String method) {
        if(!method.equals("GET")||!"https".equals(uri.getScheme())||!"appassets.androidplatform.net".equals(uri.getHost())||uri.getPort()!=-1||uri.getQuery()!=null)return blocked();
        String path=uri.getPath();if(path==null||path.contains("..")||path.contains("\\")||path.contains("\u0000"))return blocked();
        try {
            InputStream input;String mime;
            if(path.startsWith("/document/")) {byte[] data=blobs.get(path.substring(10));if(data==null)return blocked();input=new ByteArrayInputStream(data);mime="application/octet-stream";}
            else {String n=path.substring(1);if(!n.matches("[A-Za-z0-9_./-]+")||n.isEmpty())return blocked();input=getAssets().open(n);
                mime=n.endsWith(".svg")?"image/svg+xml":n.endsWith(".png")?"image/png":n.endsWith(".ico")?"image/x-icon":n.endsWith(".html")?"text/html":(n.endsWith(".js")||n.endsWith(".mjs"))?"text/javascript":n.endsWith(".css")?"text/css":n.endsWith(".wasm")?"application/wasm":n.endsWith(".ttf")?"font/ttf":n.endsWith(".otf")?"font/otf":n.endsWith(".woff2")?"font/woff2":n.endsWith(".woff")?"font/woff":n.endsWith(".json")?"application/json":n.endsWith(".webmanifest")?"application/manifest+json":"text/plain";}
            Map<String,String> headers=new HashMap<>();headers.put("Cache-Control","no-store");headers.put("X-Content-Type-Options","nosniff");
            headers.put("Content-Security-Policy","default-src 'none'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; font-src 'self' blob:; connect-src 'self'; worker-src 'self'; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'");
            return new WebResourceResponse(mime,"UTF-8",200,"OK",headers,input);
        } catch(IOException e){return blocked();}
    }
    private void reply(long id,Object data,String error) {
        JSONObject result=new JSONObject();try{result.put("ok",error==null);if(error==null)result.put("data",data==null?JSONObject.NULL:data);else result.put("error",error);}catch(JSONException ignored){}
        runOnUiThread(()->{if(isLive(EditorSession.this)&&web!=null)web.evaluateJavascript("window.NativeReply&&window.NativeReply("+id+","+result+")",null);});
    }
    private void event(String name,Object data){runOnUiThread(()->{if(isLive(EditorSession.this)&&web!=null)web.evaluateJavascript("window.NativeEvent&&window.NativeEvent("+JSONObject.quote(name)+","+String.valueOf(data)+")",null);});}
    public final class Bridge {
        /** Synchronous immutable mode capability; it does not inspect the UI-thread model. */
        @JavascriptInterface public boolean workspaceEnabled(){return !legacyTests&&!destroyed&&!activityDestroyed;}
        @JavascriptInterface public void postMessage(String message){
            if(message==null)return;
            if(message.length()>400000){java.util.regex.Matcher m=OVERSIZE_ID.matcher(message.substring(0,Math.min(64,message.length())));if(m.find())reply(Long.parseLong(m.group(1)),null,"요청이 너무 커요.");return;}
            try {
                if(!isLive(EditorSession.this))return;
                JSONObject m=new JSONObject(message);long id=m.getLong("id");String op=m.getString("op");JSONObject a=m.optJSONObject("args");if(a==null)a=new JSONObject();final JSONObject args=a;
                if(destroyed)return;
                if(op.startsWith("workspace")){runOnUiThread(()->workspaceOperation(EditorSession.this,id,op,args));return;}
                if(op.equals("takeOpenRequests")||op.equals("matchRecentSource")){
                    try{io.execute(()->{if(destroyed)return;
                        if(op.equals("takeOpenRequests"))takeOpenRequests(id);
                        else matchRecentSource(id,args.optString("id",""));
                    });}catch(RejectedExecutionException closing){reply(id,null,"앱을 닫는 중이에요.");}
                    return;
                }
                if(op.equals("startPrint")){runOnUiThread(()->startPrint(id,args));return;}
                if(op.startsWith("printPage")){receivePrintPage(id,op,args);return;}
                if(op.equals("cancelScan")){scanStop.set(true);reply(id,true,null);return;}
                if(op.equals("scan")){
                    final AtomicBoolean mine=new AtomicBoolean();scanStop.set(true);scanStop=mine;
                    try{scanner.execute(()->{try{reply(id,scan(mine),null);}catch(OutOfMemoryError e){reply(id,null,"메모리가 부족해 검색을 마치지 못했어요.");}catch(Throwable e){reply(id,null,e.getMessage()==null?"문서를 찾지 못했어요.":e.getMessage());}});}catch(RejectedExecutionException closing){reply(id,null,"앱을 닫는 중이에요.");}
                    return;
                }
                if(op.equals("exit")){runOnUiThread(()->{if(isLive(EditorSession.this)){if(legacyTests){reply(id,true,null);finish();return;}try{requestClose(EditorSession.this,null);reply(id,true,null);}catch(Exception error){reply(id,null,error.getMessage()==null?CLOSE_BUSY:error.getMessage());}}});return;}
                if(op.equals("connectFolder")){runOnUiThread(()->{
                    if(folderPickerRequest!=-1){reply(id,null,"폴더 선택을 마쳐 주세요.");return;}
                    try{Intent intent=new Intent(Intent.ACTION_OPEN_DOCUMENT_TREE);intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION|Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION|Intent.FLAG_GRANT_PREFIX_URI_PERMISSION);intent.putExtra(android.provider.DocumentsContract.EXTRA_INITIAL_URI,android.provider.DocumentsContract.buildDocumentUri(TermuxFolders.AUTHORITY,"/data/data/com.termux/files/home"));folderPickerRequest=id;launchPicker(EditorSession.this,intent,301);}catch(Exception e){folderPickerRequest=-1;reply(id,null,"폴더 선택 화면을 열지 못했어요. Termux 설치를 확인해 주세요.");}
                });return;}
                if(op.equals("fontImport")){runOnUiThread(()->{
                    if(fontPickerRequest!=-1){reply(id,null,"글꼴 선택을 마쳐 주세요.");return;}
                    if(fonts==null){reply(id,null,"글꼴 저장소를 사용할 수 없어요.");return;}
                    try{Intent intent=new Intent(Intent.ACTION_OPEN_DOCUMENT);intent.setType("*/*");intent.addCategory(Intent.CATEGORY_OPENABLE);intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);fontPickerRequest=id;launchPicker(EditorSession.this,intent,302);}catch(Exception e){fontPickerRequest=-1;reply(id,null,"글꼴 선택 화면을 열지 못했어요.");}
                });return;}
                if(op.equals("fontImportFolder")){runOnUiThread(()->{
                    if(fontFolderRequest!=-1||fontPickerRequest!=-1){reply(id,null,"글꼴 선택을 마쳐 주세요.");return;}
                    if(fonts==null){reply(id,null,"글꼴 저장소를 사용할 수 없어요.");return;}
                    try{Intent intent=new Intent(Intent.ACTION_OPEN_DOCUMENT_TREE);intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);fontFolderRequest=id;launchPicker(EditorSession.this,intent,304);}catch(Exception e){fontFolderRequest=-1;reply(id,null,"폴더 선택 화면을 열지 못했어요.");}
                });return;}
                if(op.equals("pickFile")){runOnUiThread(()->{
                    if(filePickerRequest!=-1){reply(id,null,"파일 선택을 마쳐 주세요.");return;}
                    try{
                        boolean image=args.optString("kind").equals("image");
                        filePickerKind=image?"image":"document";
                        filePickerFormats=image?null:args.optJSONArray("formats");
                        // Providers can supply generic or incorrect MIME types. Apply the document filter after reading the signature.
                        Intent intent=new Intent(Intent.ACTION_OPEN_DOCUMENT);intent.setType(image?"image/*":"*/*");intent.addCategory(Intent.CATEGORY_OPENABLE);
                        intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION|(image?0:Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION));
                        filePickerRequest=id;launchPicker(EditorSession.this,intent,303);
                    }catch(Exception e){filePickerRequest=-1;filePickerFormats=null;reply(id,null,"파일 선택 화면을 열지 못했어요.");}
                });return;}
                if(op.equals("permission")){runOnUiThread(()->{try{Intent intent=new Intent(Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,Uri.parse("package:"+getPackageName()));startActivity(intent);reply(id,true,null);}catch(Exception e){reply(id,null,"설정에서 hwpxxx의 모든 파일 접근을 허용해 주세요.");}});return;}
                io.execute(()->{try {if(destroyed)return;if(!UNGATED.contains(op)&&!Environment.isExternalStorageManager())throw new IOException("문서에 접근하려면 파일 접근을 허용해 주세요.");reply(id,operation(op,args),null);}catch(OutOfMemoryError e){sessions.clear(EditorSession.this::releaseNewSource);if(op.equals("beginSave"))releaseNewId(args.optString("id",null));reply(id,null,"메모리가 부족해 작업을 마치지 못했어요. 원본은 변경하지 않았어요.");}catch(Throwable e){if(op.equals("beginSave"))releaseNewId(args.optString("id",null));reply(id,null,e.getMessage()==null?"작업을 완료하지 못했어요.":e.getMessage());}});
            }catch(Exception ignored){}
        }
    }
    private JSONObject record(File f)throws Exception {
        String id=FileStore.sha(f.getPath().getBytes(StandardCharsets.UTF_8));documents.put(id,f);
        return obj("id",id,"name",f.getName(),"path",f.getPath(),"folder",f.getParent(),"size",f.length(),"modified",f.lastModified(),"format",documentFormat(f));
    }
    private File document(String id)throws IOException {if(termux.find(id)!=null)throw new IOException("연결 폴더 원본은 유지해요. 다른 이름으로 저장해 주세요.");if(!Environment.isExternalStorageManager())throw new IOException("문서에 접근하려면 파일 접근을 허용해 주세요.");File f=documents.get(id);if(f==null)throw new IOException("문서 목록을 새로고침한 뒤 다시 선택해 주세요.");return store.resolve(f.getPath());}
    private Object operation(String op,JSONObject a)throws Exception {
        switch(op){
            case "newDocument": {String format=a.optString("format","hwp");if(!format.matches("hwp|hwpx|hml"))throw new IOException("지원하지 않는 문서 형식이에요.");String id=newDocuments.create(format);return obj("id",id);}
            case "fontList":if(fonts==null)throw new IOException("글꼴 저장소를 사용할 수 없어요.");return new JSONObject(fonts.snapshot());
            case "fontRead": {if(fonts==null)throw new IOException("글꼴 저장소를 사용할 수 없어요.");byte[] bytes=fonts.read(a.getString("id"),a.getString("revision"));purgeBlobs();if(blobs.size()>=2)throw new IOException("다른 파일을 처리 중이에요. 잠시 뒤 다시 시도해 주세요.");String token=UUID.randomUUID().toString();putBlob(token,bytes);return obj("url","/document/"+token,"token",token);}
            case "fontDelete":if(fonts==null)throw new IOException("글꼴 저장소를 사용할 수 없어요.");fonts.delete(a.getString("id"));broadcastEvent("fontsChanged",Boolean.TRUE);return new JSONObject(fonts.snapshot());
            case "clipboardRead": {
                android.content.ClipboardManager clipboard=(android.content.ClipboardManager)getSystemService(CLIPBOARD_SERVICE);ClipData data=clipboard.getPrimaryClip();if(data==null||data.getItemCount()==0)return obj("text","","html","");
                ClipData.Item item=data.getItemAt(0);CharSequence text=item.getText();String html=item.getHtmlText();
                if(!HostState.clipboardWithinLimit(text==null?"":text.toString(),html))throw new IOException("클립보드 내용이 너무 커서 가져올 수 없어요. (글자·서식 합계 256KB까지)");
                JSONObject result=obj("text",text==null?"":text.toString(),"html",html==null?"":html);
                Uri imageUri=item.getUri();
                if(imageUri!=null&&"content".equals(imageUri.getScheme())){
                    try{
                    byte[] raw=ProviderRead.read(resources->{
                        String type=getContentResolver().getType(imageUri);
                        if(type==null||!type.matches("image/(png|jpeg|gif|webp|bmp)"))return null;
                        InputStream input=resources.own(getContentResolver().openInputStream(imageUri));if(input==null)throw new IOException("클립보드 이미지를 읽지 못했어요.");return FileStore.bounded(input,FileStore.MAX_BYTES);
                    });
                    if(raw!=null){
                            validateImage(raw);byte[] png=raw;
                            if(!(raw.length>8&&raw[0]==(byte)137&&raw[1]==80&&raw[2]==78&&raw[3]==71)){Bitmap bitmap=BitmapFactory.decodeByteArray(raw,0,raw.length);if(bitmap==null)throw new IOException("클립보드 이미지를 읽지 못했어요.");try{ByteArrayOutputStream encoded=new ByteArrayOutputStream();bitmap.compress(Bitmap.CompressFormat.PNG,100,encoded);png=encoded.toByteArray();}finally{bitmap.recycle();}}
                            if(png.length>FileStore.MAX_BYTES)throw new IOException("클립보드 이미지가 32MB를 넘어요.");
                            purgeBlobs();if(blobs.size()>=2)throw new IOException("다른 파일을 처리 중이에요. 잠시 뒤 다시 시도해 주세요.");
                            String token=UUID.randomUUID().toString();putBlob(token,png);result.put("image",obj("url","/document/"+token,"token",token,"mime","image/png","size",png.length));
                        }
                    }catch(Exception unreadable){if((text==null||text.length()==0)&&(html==null||html.isEmpty()))throw new IOException("클립보드 이미지를 읽지 못했어요.",unreadable);}
                }
                return result;
            }
            case "historyList":return historyList();
            case "beginHistory":return beginState(a,"history");
            case "finishHistory":return finishHistory(a);
            case "readHistory":return readHistory(a);
            case "deleteHistory": {String id=a.getString("id");if(!HostState.validHistoryId(id))throw new IOException("기록 ID가 올바르지 않아요.");state().delete(HISTORY,id);return true;}
            case "clearHistory":state().clear(HISTORY);return true;
            case "recentList":return recentList();
            case "recentAdd":return recentAdd(a);
            case "recentOpen":return recentOpen(a);
            case "recentRemove":recents.remove(a.getString("id"));return true;
            case "recentClear":recents.clear();return true;
            case "beginClipboardImage": {
                if(sessions.upload!=null&&System.currentTimeMillis()-sessions.upload.started<120000)throw new IOException("저장 중이에요. 잠시 기다려 주세요.");
                Upload u=new Upload();u.kind="clipimage";u.token=UUID.randomUUID().toString();u.length=a.getInt("length");
                if(u.length<8||u.length>FileStore.MAX_BYTES)throw new IOException("클립보드 이미지의 크기가 올바르지 않아요.");
                String text=a.optString("text",""),html=a.optString("html","");if(!HostState.clipboardWithinLimit(text,html))throw new IOException("복사한 내용이 너무 커서 클립보드에 넣을 수 없어요. (글자·서식 합계 256KB까지)");
                Map<String,String> info=new LinkedHashMap<>();info.put("text",text);info.put("html",html);u.info=info;setUpload(u);return u.token;
            }
            case "finishClipboardImage": {Upload u=requireUpload(a);try{
                if(!u.kind.equals("clipimage")||u.out.size()!=u.length)throw new IOException("클립보드 이미지 크기가 일치하지 않아요.");
                byte[] png=u.out.toByteArray();if(png.length<8||png[0]!=(byte)137||png[1]!=80||png[2]!=78||png[3]!=71||png[4]!=13||png[5]!=10||png[6]!=26||png[7]!=10)throw new IOException("PNG 이미지만 복사할 수 있어요.");
                validateImage(png);Uri uri=ClipboardImageProvider.publish(MainActivity.this,png);String text=u.info.get("text"),html=u.info.get("html");
                ClipData.Item item=new ClipData.Item(text,html.isEmpty()?null:html,null,uri);
                String[] types=html.isEmpty()?new String[]{"text/plain","image/png"}:new String[]{"text/plain","text/html","image/png"};
                ((android.content.ClipboardManager)getSystemService(CLIPBOARD_SERVICE)).setPrimaryClip(new ClipData(new ClipDescription("hwpxxx",types),item));
                return true;
            }finally{sessions.upload=null;}}
            case "clipboardWrite": {String text=a.optString("text",""),html=a.optString("html","");if(!HostState.clipboardWithinLimit(text,html))throw new IOException("복사한 내용이 너무 커서 클립보드에 넣을 수 없어요. (글자·서식 합계 256KB까지)");android.content.ClipboardManager clipboard=(android.content.ClipboardManager)getSystemService(CLIPBOARD_SERVICE);clipboard.setPrimaryClip(html.isEmpty()?ClipData.newPlainText("hwpxxx",text):ClipData.newHtmlText("hwpxxx",text,html));return true;}
            case "status": {roots=refreshRoots();JSONArray volumes=new JSONArray();for(int i=0;i<roots.size();i++)volumes.put(obj("path",roots.get(i).getPath(),"name",i==0?"내장 저장공간":"SD 카드 · "+roots.get(i).getName()));return obj("permission",Environment.isExternalStorageManager(),"connectedFolders",termux.list(),"volumes",volumes,"version",BuildConfig.VERSION_NAME,"engine","rhwp "+BuildConfig.ENGINE_VERSION);}
            case "disconnectFolder":termux.disconnect(a.getString("id"));broadcastEvent("foldersChanged",Boolean.TRUE);return true;
            case "listDirs": {
                File dir=store.resolve(a.getString("path"));if(!dir.isDirectory()||!dir.canRead())throw new IOException("폴더를 열 수 없어요. 접근 권한을 확인해 주세요.");
                File[] children=dir.listFiles();if(children==null)throw new IOException("폴더 목록을 읽지 못했어요.");JSONArray result=new JSONArray();int n=0;
                // Names of documents and exports already here, so the save dialog can show a name clash before the user confirms. Names only; never a save target.
                JSONArray files=new JSONArray();boolean filesTruncated=false;
                for(File f:children){
                    if(f.getName().startsWith("."))continue;
                    if(!f.isDirectory()){if(f.isFile()&&exportExtension(f.getName()).matches("hwp|hwpx|hml|pdf|html|htm|doc|mhtml|mht|txt|svg|png|jpg|jpeg")){if(files.length()<2000)files.put(f.getName());else filesTruncated=true;}continue;}try{store.resolve(f.getPath());}catch(IOException e){continue;}if(++n>3000)throw new IOException("하위 폴더가 너무 많아요. 다른 위치를 선택해 주세요.");String[] entries=f.list();result.put(obj("path",f.getPath(),"name",f.getName(),"modified",f.lastModified(),"count",entries==null?JSONObject.NULL:entries.length));}
                return obj("path",dir.getPath(),"writable",dir.canWrite(),"folders",result,"files",files,"filesTruncated",filesTruncated);
            }
            case "mkdir": {File f=store.createFolder(a.getString("parent"),a.getString("name"));return obj("path",f.getPath());}
            case "read": {
                String id=a.getString("id");TermuxFolders.Ref linked=termux.find(id);byte[] data;JSONObject meta;String format;
                SelectedFile selected=selectedFiles.get(id);
                if(selected!=null){data=readProviderBytes(selected.uri,FileStore.MAX_BYTES);meta=selectedRecord(id,selected);format=selected.format;}
                else if(linked!=null){data=termux.read(linked);meta=termux.record(linked);format=linked.format;}else{File f=document(id);data=store.read(f.getPath());meta=record(f);format=documentFormat(f);}
                // The engine gets the checked bytes (an rhwp HWPX trimmed of its deflate slack); sha stays the file's own, the save baseline.
                byte[] parsed=data;
                if(format.equals("image"))validateImage(data);
                else {
                    parsed=ExportStore.documentForRead(data,format);
                    if(format.equals("pdf")||(format.equals("hwp")&&FileStore.hasHwp3Header(data)))meta.put("readOnly",true);
                }
                purgeBlobs();if(blobs.size()>=2)throw new IOException("다른 문서를 처리 중이에요. 잠시 뒤 다시 시도해 주세요.");String token=UUID.randomUUID().toString();putBlob(token,parsed);return obj("url","/document/"+token,"token",token,"sha",FileStore.sha(data),"meta",meta);
            }
            case "release":{String token=a.getString("token");blobs.remove(token);blobTimes.remove(token);return true;}
            case "delete": {String id=a.getString("id");File f=document(id);store.delete(f.getPath());documents.remove(id);return true;}
            case "move": {File src=document(a.getString("id"));File dest=store.move(src.getPath(),a.getString("parent"),src.getName());documents.remove(a.getString("id"));return record(dest);}
            case "rename": {File src=document(a.getString("id"));String name=a.getString("name");if(!FileStore.ext(new File(name)).equals(FileStore.ext(src)))throw new IOException("확장자는 변경할 수 없어요.");File dest=store.move(src.getPath(),src.getParent(),name);documents.remove(a.getString("id"));return record(dest);}
            case "beginPdf": {
                releaseStalePdf();
                if(pdf!=null)throw new IOException("다른 PDF를 만들고 있어요.");
                String target=store.resolve(a.getString("target")).getPath();
                if(!target.endsWith(".pdf")||new File(target).exists())throw new IOException("같은 이름의 파일이 있거나 PDF 이름이 올바르지 않아요.");
                int count=a.getInt("count");
                if(count<1)throw new IOException("PDF로 저장할 쪽이 없어요.");
                pdfStage=File.createTempFile("offline-pdf-",".pdf",getCacheDir());
                boolean opened=false;
                try {
                    pdf=new RasterPdf(new BufferedOutputStream(new FileOutputStream(pdfStage)),FileStore.MAX_BYTES);
                    pdfTarget=target;pdfCount=count;pdfIndex=0;pdfTouched=System.currentTimeMillis();opened=true;
                    return true;
                } finally {if(!opened)closePdf();}
            }
            case "beginPdfPage": {
                if(pdf==null||sessions.upload!=null||a.getInt("index")!=pdfIndex)throw new IOException("PDF 페이지 순서가 올바르지 않아요.");
                Upload u=new Upload();u.kind="pdf";u.token=UUID.randomUUID().toString();u.length=a.getInt("length");u.width=a.getInt("width");u.height=a.getInt("height");
                if(u.length<8||u.length>RasterPdfPage.MAX_PNG_BYTES||u.width<36||u.height<36||u.width>2000||u.height>2000)throw new IOException("PDF 페이지의 크기가 너무 커요.");
                pdfTouched=System.currentTimeMillis();setUpload(u);return u.token;
            }
            case "finishPdfPage": {
                Upload u=requireUpload(a);
                if(pdf==null||!u.kind.equals("pdf")||u.out.size()!=u.length)throw new IOException("PDF 페이지 데이터가 일치하지 않아요.");
                boolean written=false;
                try {
                    RasterPdfPage.write(pdf,u.out.toByteArray(),u.width,u.height,new RasterPdf.Box(0,0,u.width,u.height),()->destroyed);
                    pdfIndex++;pdfTouched=System.currentTimeMillis();written=true;
                    return true;
                } finally {
                    sessions.upload=null;
                    if(!written)closePdf();
                }
            }
            case "finishPdf": {
                if(pdf==null||pdfIndex!=pdfCount)throw new IOException("PDF 페이지가 모두 준비되지 않았어요.");
                try {
                    if(!Environment.isExternalStorageManager())throw new IOException("파일 접근 권한을 확인해 주세요.");
                    pdf.finish(()->destroyed);
                    byte[] bytes;
                    try(InputStream in=new FileInputStream(pdfStage)){bytes=FileStore.bounded(in,FileStore.MAX_BYTES);}
                    store.write(pdfTarget,bytes,null,false);
                    return obj("path",pdfTarget);
                } finally {closePdf();}
            }
            case "abortPdf":if(sessions.abortPdf(a.optString("token",null)))closePdf();return true;
            case "beginExport": {
                if(sessions.upload!=null&&System.currentTimeMillis()-sessions.upload.started<120000)throw new IOException("저장 중이에요. 잠시 기다려 주세요.");Upload u=new Upload();u.kind="export";u.token=UUID.randomUUID().toString();File target=store.resolve(a.getString("target"));FileStore.name(target.getName());String ext=exportExtension(target.getName());if(!ext.matches("html|htm|doc|mhtml|mht|txt|svg|png|jpg|jpeg|hml"))throw new IOException("지원하지 않는 내보내기 형식이에요.");if(target.exists())throw new IOException("같은 이름의 파일이 있어요. 이름을 바꿔 주세요.");u.target=target.getPath();u.length=a.getInt("length");if(u.length<1||u.length>FileStore.MAX_BYTES)throw new IOException("내보내기 결과가 32MB를 넘거나 비어 있어요.");setUpload(u);return u.token;
            }
            case "finishExport": {Upload u=requireUpload(a);try{if(!u.kind.equals("export")||u.out.size()!=u.length)throw new IOException("내보내기 크기가 일치하지 않아요.");byte[] bytes=u.out.toByteArray();if(exportExtension(u.target).equals("hml"))validateDocument(bytes,"hml");File target=writeAdditional(u.target,bytes,null,false);return obj("path",target.getPath());}finally{sessions.upload=null;}}
            case "beginSave": {
                // A session older than two minutes is treated as abandoned rather than blocking every later save.
                if(sessions.upload!=null&&System.currentTimeMillis()-sessions.upload.started<120000)throw new IOException("저장 중이에요. 잠시 기다려 주세요.");
                Upload u=new Upload();u.token=UUID.randomUUID().toString();u.sourceId=a.getString("id");try{TermuxFolders.Ref linked=termux.find(u.sourceId);
                File src;if(newDocuments.containsKey(u.sourceId)){
                    if(a.optBoolean("replace",false))throw new IOException("새 문서는 다른 이름으로 저장해 주세요.");
                    src=new File("untitled."+newDocuments.get(u.sourceId));
                }else if(selectedFiles.containsKey(u.sourceId)){
                    if(a.optBoolean("replace",false))throw new IOException("선택한 파일 원본은 유지해요. 다른 이름으로 저장해 주세요.");src=new File(selectedFiles.get(u.sourceId).name);
                }else if(u.sourceId.startsWith("draft:")){
                    // A recovered edit is only ever saved as a new copy; the original document is never its save target.
                    if(drafts==null||!DraftStore.validKey(u.sourceId.substring(6)))throw new IOException("복구 항목을 찾을 수 없어요.");
                    if(a.optBoolean("replace",false))throw new IOException("복구한 내용은 다른 이름으로 저장해 주세요.");
                    String selectedKey=u.sourceId.substring(6);src=new File(drafts.info(selectedKey).get("name"));
                } else {src=linked==null?document(u.sourceId):new File(linked.name);if(linked!=null&&a.optBoolean("replace",false))throw new IOException("연결 폴더 원본은 유지해요. 다른 이름으로 저장해 주세요.");}u.target=store.resolve(a.getString("target")).getPath();u.replace=a.optBoolean("replace",false);u.backup=u.replace&&a.optBoolean("backup",false);u.sha=a.optString("sha","");u.length=a.getInt("length");
                // "Save as" onto an existing file the user confirmed replacing (like Hancom/Word): another file than the open document. The
                // existing file is hashed now, kept as a backup and replaced atomically only if it is still the same bytes at finishSave.
                if(!u.replace&&a.optBoolean("overwrite",false)){File existing=new File(u.target);if(!existing.isFile())throw new IOException("덮어쓸 파일을 찾을 수 없어요. 다시 골라 주세요.");
                    if(existing.getCanonicalPath().equals(src.getCanonicalPath()))throw new IOException("지금 연 문서예요. 저장(Ctrl+S)을 눌러 주세요.");
                    u.overwrite=true;u.replace=true;u.backup=true;u.sha=FileStore.sha(store.read(u.target));}
                if(u.length<8||u.length>FileStore.MAX_BYTES)throw new IOException("저장할 문서가 너무 커요.");
                // Explicit desktop format conversion is allowed only when creating a new copy.
                String format=a.optString("format",documentFormat(src));if(!format.matches("hwp|hwpx|hml")||!documentFormat(new File(u.target)).equals(format))throw new IOException("저장할 문서 형식이 일치하지 않아요.");
                if(u.replace&&!u.overwrite&&!format.equals(documentFormat(src)))throw new IOException("원래 문서 형식을 유지해 주세요.");
                // Same-file desktop saves require a baseline hash and retain the original HWP backup policy.
                u.studio=a.optBoolean("studio",false);if(u.studio&&u.replace){if(!u.sha.matches("[0-9a-f]{64}"))throw new IOException("원본 확인 정보가 없어요. 문서를 다시 열어 주세요.");u.backup=true;}
                if(u.replace&&!u.overwrite&&!u.target.equals(src.getPath()))throw new IOException("원본 저장 경로가 일치하지 않아요.");
                if(!u.replace&&new File(u.target).exists())throw new IOException("같은 이름의 파일이 있어요. 이름이나 폴더를 바꿔 주세요.");setUpload(u);return u.token;}catch(Exception|Error failed){releaseNewSource(u);throw failed;}
            }
            case "saveChunk": {Upload u=requireAnyUpload(a);if(a.getInt("seq")!=u.seq++)throw new IOException("저장 순서가 올바르지 않아요.");String b=a.getString("base64");if(b.length()>350000)throw new IOException("저장 조각이 너무 커요.");byte[] data=android.util.Base64.decode(b,android.util.Base64.DEFAULT);if(u.out.size()+data.length>u.length)throw new IOException("저장 크기가 일치하지 않아요.");u.out.write(data);return true;}
            case "abortSave":sessions.abort(a.optString("token",null),this::releaseNewSource);return true;
            case "finishSave": {Upload u=requireUpload(a);try{if(!u.kind.equals("document")||u.out.size()!=u.length)throw new IOException("저장 크기가 일치하지 않아요.");byte[] bytes=FileStore.storable(u.out.toByteArray(),FileStore.ext(new File(u.target)));
                synchronized(FileStore.class){
                File backup=null;
                if(u.backup){try{backup=u.studio?new ExportStore(store).backup(u.target,u.sha,new java.text.SimpleDateFormat("yyyyMMdd-HHmmss",Locale.ROOT).format(new Date())):store.backup(u.target,u.sha,new java.text.SimpleDateFormat("yyyyMMdd-HHmmss",Locale.ROOT).format(new Date()));}catch(IOException e){throw new IOException("원본 백업을 만들지 못해 저장을 멈췄어요. 원본은 변경하지 않았어요. "+e.getMessage(),e);}}
                try{File dest;if(documentFormat(new File(u.target)).equals("hml")){validateDocument(bytes,"hml");dest=writeAdditional(u.target,bytes,u.sha,u.replace);}else dest=store.write(u.target,bytes,u.sha,u.replace);newDocuments.remove(u.sourceId);return obj("meta",record(dest),"sha",FileStore.sha(bytes),"backup",backup==null?JSONObject.NULL:record(backup));}
                catch(IOException e){if(backup!=null){if(originalIntact(u))backup.delete();else throw new IOException(e.getMessage()+" 원본 백업은 지우지 않고 남겨 두었어요: "+backup.getName(),e);}throw e;}
                }
            }finally{sessions.upload=null;releaseNewSource(u);}}
            case "beginDraft": {
                if(drafts==null)throw new IOException("복구 저장소를 사용할 수 없어요.");
                if(sessions.draft!=null&&System.currentTimeMillis()-sessions.draft.started<120000)throw new IOException("복구 자료를 저장하고 있어요.");
                Upload u=new Upload();u.kind="draft";u.token=UUID.randomUUID().toString();u.sourceId=a.getString("id");u.length=a.getInt("length");
                if(u.length<8||u.length>FileStore.MAX_BYTES)throw new IOException("복구 자료의 크기가 올바르지 않아요.");
                Map<String,String> info=new LinkedHashMap<>();info.put("name",clip(a.optString("name"),240));info.put("path",clip(a.optString("path"),2000));info.put("folder",clip(a.optString("folder"),2000));info.put("format",a.getString("format"));info.put("encrypted",a.optBoolean("encrypted",false)?"true":"false");info.put("external",a.optBoolean("external",false)?"true":"false");info.put("lossy",a.optBoolean("lossy",false)?"true":"false");info.put("docId",clip(a.optString("docId"),200));
                u.info=info;sessions.draft=u;return u.token;
            }
            case "finishDraft": {
                String token=a.getString("token");Upload u=sessions.draft;if(u==null||!u.token.equals(token))throw new IOException("복구 저장 세션이 만료되었어요.");
                try{if(!u.kind.equals("draft")||u.out.size()!=u.length)throw new IOException("복구 자료 크기가 일치하지 않아요.");
                    if(destroyed)throw new IOException("문서가 닫혔어요.");
                    String key=u.sourceId.startsWith("draft:")?u.sourceId.substring(6):DraftStore.key(u.sourceId);drafts.write(key,u.info,u.out.toByteArray());return obj("key",key);
                }finally{sessions.draft=null;}
            }
            case "abortDraft":sessions.abort(a.optString("token",null),this::releaseNewSource);return true;
            case "listDrafts": {JSONArray out=new JSONArray();if(drafts!=null)for(Map<String,String> m:drafts.list())out.put(draftJson(m));return out;}
            case "readDraft": {
                if(drafts==null)throw new IOException("복구 저장소를 사용할 수 없어요.");
                String key=draftKey(a);Map<String,String> m=drafts.info(key);byte[] data=drafts.read(key);
                purgeBlobs();if(blobs.size()>=2)throw new IOException("다른 문서를 처리 중이에요. 잠시 뒤 다시 시도해 주세요.");String token=UUID.randomUUID().toString();putBlob(token,data);
                JSONObject meta=obj("id","draft:"+key,"name",m.get("name"),"path",m.get("path"),"folder",m.get("folder"),"size",data.length,"modified",Long.parseLong(m.get("savedAt")),"format",m.get("format"),"external",true,"draft",true,"encrypted","true".equals(m.get("encrypted")));
                return obj("url","/document/"+token,"token",token,"sha",FileStore.sha(data),"meta",meta);
            }
            case "discardDraft": {if(drafts==null)return true;String key=draftKey(a);if(DraftStore.validKey(key))drafts.delete(key);return true;}
            default:throw new IOException("지원하지 않는 작업이에요.");
        }
    }
    /** Release an abandoned direct PDF before accepting a new export from this editor. */
    private void releaseStalePdf(){
        if(pdf!=null&&System.currentTimeMillis()-pdfTouched>120000){sessions.abortPdf(null);closePdf();}
    }
    private void closePdf(){
        if(pdf!=null){try{pdf.close();}catch(IOException ignored){}pdf=null;}
        if(pdfStage!=null){pdfStage.delete();pdfStage=null;}
    }
    // ---- encrypted private state: document history + recent documents (PrivateStateStore, AndroidKeystore AES-256-GCM key) ----
    private final String HISTORY="history";
    private PrivateStateStore state()throws IOException {return services.state();}
    private JSONObject jsonOf(byte[] bytes)throws Exception {return new JSONObject(new String(bytes,StandardCharsets.UTF_8));}
    private Object historyList()throws Exception {
        PrivateStateStore store=state();JSONArray entries=new JSONArray();
        for(PrivateStateStore.Record record:store.list(HISTORY)){try{JSONObject meta=jsonOf(record.meta);meta.put("id",record.id);entries.put(meta);}catch(Exception unreadable){/* counted below via the store's corrupt counter */}}
        return obj("entries",entries,"unreadable",store.lastListCorruptCount());
    }
    private Object beginState(JSONObject a,String kind)throws Exception {
        if(sessions.state!=null&&System.currentTimeMillis()-sessions.state.started<120000)throw new IOException("기록을 저장하고 있어요. 잠시 기다려 주세요.");
        String id=a.getString("id"),metaText=a.getString("meta");int length=a.getInt("length");
        if(!HostState.validHistoryId(id))throw new IOException("기록 ID가 올바르지 않아요.");
        if(!HostState.validMeta(metaText))throw new IOException("기록 정보가 올바르지 않아요.");
        JSONObject meta=new JSONObject(metaText);if(!id.equals(meta.optString("id")))throw new IOException("기록 정보가 ID와 맞지 않아요.");
        if(length<1||length>FileStore.MAX_BYTES)throw new IOException("기록이 비어 있거나 32MB를 넘어요.");
        state();Upload u=new Upload();u.kind=kind;u.token=UUID.randomUUID().toString();u.sourceId=id;u.length=length;Map<String,String> info=new LinkedHashMap<>();info.put("meta",metaText);u.info=info;sessions.state=u;return u.token;
    }
    private Object finishHistory(JSONObject a)throws Exception {
        String token=a.getString("token");Upload u=sessions.state;if(u==null||!u.token.equals(token))throw new IOException("기록 저장 세션이 만료되었어요.");
        try{if(!u.kind.equals("history")||u.out.size()!=u.length)throw new IOException("기록 크기가 일치하지 않아요.");
            JSONObject meta=new JSONObject(u.info.get("meta"));meta.put("byteLength",u.length);
            state().put(HISTORY,u.sourceId,meta.toString().getBytes(StandardCharsets.UTF_8),u.out.toByteArray());return true;
        }finally{sessions.state=null;}
    }
    private Object readHistory(JSONObject a)throws Exception {
        String id=a.getString("id");if(!HostState.validHistoryId(id))throw new IOException("기록 ID가 올바르지 않아요.");
        PrivateStateStore.Record record=state().get(HISTORY,id);if(record==null)return JSONObject.NULL;
        purgeBlobs();if(blobs.size()>=2)throw new IOException("다른 문서를 처리 중이에요. 잠시 뒤 다시 시도해 주세요.");
        String token=UUID.randomUUID().toString();putBlob(token,record.payload);return obj("url","/document/"+token,"token",token);
    }
    private Object recentList()throws Exception {
        PrivateStateStore store=state();JSONArray out=new JSONArray();
        for(PrivateStateStore.Record record:store.list(RECENT)){try{JSONObject meta=jsonOf(record.meta);out.put(obj("id",record.id,"fileName",meta.getString("fileName"),"sourceFormat",meta.getString("sourceFormat"),"openedAt",meta.getLong("openedAt"),"reopenable",meta.getBoolean("reopenable")));}catch(Exception unreadable){}}
        return out;
    }
    /** The source is resolved natively from the host's opaque id; the page never supplies a path or URI. Sources that cannot be reopened later are stored as names only. */
    private Object recentAdd(JSONObject a)throws Exception {
        String fileName=clip(a.optString("fileName"),240),format=a.optString("sourceFormat","hwp"),sourceId=a.optString("sourceId","");
        File file=documents.get(sourceId);SelectedFile selected=selectedFiles.get(sourceId);
        recents.add(fileName,format,file==null?null:file.getPath(),selected==null?null:selected.uri.toString(),(kind,source,openedAt)->{
            JSONObject meta=obj("fileName",fileName,"sourceFormat",format,"openedAt",openedAt,"reopenable",kind!=null);
            if(kind!=null){meta.put("kind",kind);meta.put(kind,source);}
            return meta.toString().getBytes(StandardCharsets.UTF_8);
        });
        return true;
    }
    private void matchRecentSource(long request,String id){
        try{
            if(!HostState.validRecentId(id)){reply(request,false,null);return;}
            PrivateStateStore.Record record=state().get(RECENT,id);
            if(record==null){reply(request,false,null);return;}
            JSONObject meta=jsonOf(record.meta);String kind=meta.optString("kind","");
            String uriKey=kind.equals("uri")?id:"";
            String handle=kind.equals("path")?FileStore.sha(meta.getString("path").getBytes(StandardCharsets.UTF_8)):"";
            if(uriKey.isEmpty()&&handle.isEmpty()){reply(request,false,null);return;}
            runOnUiThread(()->matchOpenSource(this,uriKey,handle,matched->reply(request,matched,null)));
        }catch(Exception|OutOfMemoryError unavailable){reply(request,false,null);}
    }
    private Object recentOpen(JSONObject a)throws Exception {
        String id=a.getString("id");PrivateStateStore.Record record=state().get(RECENT,id);
        if(record==null)throw new IOException(HostState.coded("NotFound","최근 문서 목록에서 찾을 수 없어요."));
        JSONObject meta=jsonOf(record.meta);String kind=meta.optString("kind","");
        if(kind.equals("path")){
            if(!Environment.isExternalStorageManager())throw new IOException(HostState.coded("NotAllowed","문서에 접근하려면 파일 접근을 허용해 주세요."));
            File file;try{file=store.resolve(meta.getString("path"));}catch(IOException outside){throw new IOException(HostState.coded("NotAllowed","이 위치의 문서는 열 수 없어요."));}
            if(!file.isFile())throw new IOException(HostState.coded("NotFound","문서를 찾을 수 없어요. 옮기거나 지웠는지 확인해 주세요."));
            return record(file);
        }
        if(kind.equals("uri")){
            Uri uri=Uri.parse(meta.getString("uri"));boolean granted=false;
            for(UriPermission permission:getContentResolver().getPersistedUriPermissions())if(permission.getUri().equals(uri)&&permission.isReadPermission())granted=true;
            if(!granted)throw new IOException(HostState.coded("NotAllowed","이 파일의 접근 권한이 없어졌어요. 다시 선택해 주세요."));
            try{return registerSelection(uri,"document",null);}
            catch(FileNotFoundException gone){throw new IOException(HostState.coded("NotFound","문서를 찾을 수 없어요."));}
            catch(SecurityException denied){throw new IOException(HostState.coded("NotAllowed","이 파일의 접근 권한이 없어졌어요. 다시 선택해 주세요."));}
        }
        throw new IOException(HostState.coded("NotAllowed","이 문서는 다시 선택해야 열 수 있어요."));
    }
    /** A failed write only discards its backup when the original still holds exactly the bytes the backup copied; otherwise the backup is the only good copy. */
    private boolean originalIntact(Upload u){try{return u.sha!=null&&!u.sha.isEmpty()&&FileStore.sha(store.read(u.target)).equals(u.sha);}catch(Exception unreadable){return false;}}
    private void setUpload(Upload value){Upload previous=sessions.upload;sessions.upload=value;releaseNewSource(previous);}
    private void releaseNewId(String id){if(id!=null&&id.startsWith("new:")&&!sessions.referencesSource(id))newDocuments.remove(id);}
    private void releaseNewSource(Upload value){if(value!=null)releaseNewId(value.sourceId);}
    private Upload requireUpload(JSONObject a)throws Exception{if(sessions.upload==null||!sessions.upload.token.equals(a.getString("token")))throw new IOException("저장 세션이 만료되었어요.");return sessions.upload;}
    private String documentFormat(File file){return ExportStore.documentFormat(file);}
    private String exportExtension(String name){return ExportStore.extension(name);}
    private void validateImage(byte[] bytes)throws IOException {
        BitmapFactory.Options options=new BitmapFactory.Options();options.inJustDecodeBounds=true;BitmapFactory.decodeByteArray(bytes,0,bytes.length,options);
        if(options.outWidth<1||options.outHeight<1||(long)options.outWidth*options.outHeight>25000000)throw new IOException("이미지 형식을 확인하지 못했거나 이미지가 너무 커요.");
    }
    private void validateDocument(byte[] bytes,String format)throws IOException {ExportStore.validateDocument(bytes,format);}
    private JSONObject selectedRecord(String id,SelectedFile file)throws JSONException{return obj("id",id,"name",file.name,"folder","선택한 파일","size",file.size,"modified",0,"format",file.format,"mime",file.mime,"external",true,"uriKey",HostState.recentId("uri:"+file.uri));}
    private File writeAdditional(String target,byte[] bytes,String expectedSha,boolean replace)throws IOException {return new ExportStore(store).write(target,bytes,expectedSha,replace);}
    private void startPrint(long id,JSONObject args){
        if(!isLive(this))return;
        if(printAdapter!=null){reply(id,null,"열려 있는 인쇄 작업을 마쳐 주세요.");return;}
        try {
            long job=args.getLong("job");
            int count=args.getInt("count");
            if(job<1||count<1)throw new IOException("인쇄할 쪽을 확인하지 못했어요.");
            String name=clip(args.optString("name","문서"),160);
            RasterPrintAdapter adapter=new RasterPrintAdapter(job,count,new RasterPrintAdapter.Events(){
                @Override public void send(String type,Object... fields){
                    try{event(type,obj(fields));}catch(JSONException ignored){}
                }
                @Override public void finished(RasterPrintAdapter ended){
                    if(printAdapter!=ended)return;
                    printAdapter=null;
                    send("printEnd","job",job);
                    if(!visible||!activityResumed)pauseWebUnlessPrinting();
                }
            });
            printAdapter=adapter;
            try {
                PrintManager manager=(PrintManager)getSystemService(PRINT_SERVICE);
                if(manager.print(name.isEmpty()?"hwpxxx":name,adapter,null)==null)throw new IllegalStateException();
            } catch(RuntimeException|OutOfMemoryError error) {
                adapter.close();printAdapter=null;
                throw new IOException("인쇄 서비스를 열지 못했어요.",error);
            }
            reply(id,true,null);
        } catch(Exception error){reply(id,null,error.getMessage());}
    }
    private void receivePrintPage(long id,String op,JSONObject args){
        RasterPrintAdapter.PageTransfer page=null;
        try {
            RasterPrintAdapter adapter=printAdapter;
            if(adapter==null)throw RasterPrintAdapter.stalePage();
            page=adapter.requirePage(args.getString("token"));
            switch(op){
                case "printPageBegin":page.begin(args.getInt("length"),args.getDouble("width"),args.getDouble("height"));break;
                case "printPageChunk":page.chunk(args.getInt("seq"),args.getString("base64"));break;
                case "printPageEnd":page.finish();break;
                case "printPageFail":page.fail(new IOException(clip(args.optString("message"),160)));break;
                default:throw RasterPrintAdapter.stalePage();
            }
            reply(id,true,null);
        } catch(Exception error){
            if(page!=null)page.fail(error);
            reply(id,null,error.getMessage()==null?"인쇄 쪽을 받지 못했어요.":error.getMessage());
        } catch(OutOfMemoryError exhausted){
            String message="메모리가 부족해 인쇄 쪽을 받지 못했어요.";
            if(page!=null)page.fail(new IOException(message));
            reply(id,null,message);
        }
    }
    private Upload requireAnyUpload(JSONObject a)throws Exception{String token=a.getString("token");if(sessions.draft!=null&&sessions.draft.token.equals(token))return sessions.draft;if(sessions.state!=null&&sessions.state.token.equals(token))return sessions.state;return requireUpload(a);}
    private String clip(String s,int max){return s==null?"":s.length()>max?s.substring(0,max):s;}
    private JSONObject draftJson(Map<String,String> m)throws JSONException{return obj("key",m.get("key"),"name",m.get("name"),"path",m.get("path"),"folder",m.get("folder"),"format",m.get("format"),"size",Long.parseLong(m.get("size")),"savedAt",Long.parseLong(m.get("savedAt")),"encrypted","true".equals(m.get("encrypted")),"external","true".equals(m.get("external")),"lossy","true".equals(m.get("lossy")),"docId",m.getOrDefault("docId",""));}
    private String draftKey(JSONObject a)throws Exception{String key=a.optString("key","");if(!key.isEmpty())return key;String id=a.getString("id");return id.startsWith("draft:")?id.substring(6):DraftStore.key(id);}
    private Object scan(AtomicBoolean stop)throws Exception {
        int count=0,skipped=0,visited=0;boolean limit=false;
        // Linked Termux folders first: they are few and chosen on purpose, and a device with a huge shared storage must not hide them.
        TermuxFolders.Scan linked=termux.scan(stop,LINKED_SHARE,b->event("scanBatch",b),(f,d)->{try{event("scanProgress",obj("folders",f,"documents",d));}catch(JSONException ignored){}});
        count+=linked.count;skipped+=linked.skipped;limit=linked.limited;visited=linked.folders;
        ArrayDeque<File> dirs=new ArrayDeque<>(Environment.isExternalStorageManager()&&!stop.get()?roots:Collections.emptyList());Set<String> seen=new HashSet<>();JSONArray batch=new JSONArray();
        final int budget=SCAN_LIMIT-count;int found=0;
        while(!dirs.isEmpty()&&!stop.get()) {
            File d=dirs.removeFirst();try{d=store.resolve(d.getPath());}catch(IOException e){continue;}
            if(!seen.add(d.getPath()))continue;if(++visited>50000+linked.folders){limit=true;break;}
            File[] files=d.listFiles();if(files==null){skipped++;continue;}
            for(File f:files) {
                if(stop.get())break;if(f.getName().startsWith("."))continue;
                boolean dir=f.isDirectory();if(!dir&&documentFormat(f).isEmpty())continue;
                try{f=store.resolve(f.getPath());}catch(IOException e){continue;}
                if(f.isDirectory()){int baseDepth=roots.get(0).toPath().getNameCount();if(f.toPath().getNameCount()-baseDepth<64)dirs.addLast(f);}
                else if(!dir){
                    if(++found>budget){limit=true;dirs.clear();break;}
                    batch.put(record(f));if(batch.length()>=24){event("scanBatch",batch);batch=new JSONArray();}
                }
            }
            if(visited%25==0)event("scanProgress",obj("folders",visited,"documents",count+Math.min(found,budget)));
        }
        if(batch.length()>0)event("scanBatch",batch);
        count+=Math.min(found,budget);
        return obj("cancelled",stop.get(),"limited",limit,"skipped",skipped,"count",count);
    }
    /** Only detached bytes cross the deadline. Late workers never import fonts or register a source. */
    private byte[] readProviderBytes(Uri uri,int maximum)throws Exception {
        return ProviderRead.read(resources->{InputStream input=resources.own(getContentResolver().openInputStream(uri));if(input==null)throw new IOException("파일을 읽지 못했어요.");return FileStore.bounded(input,maximum);});
    }
    /** Validate the provider's bytes before publishing a source handle or matching it to a shared-storage file. */
    private JSONObject registerSelection(Uri uri,String kind,JSONArray formats)throws Exception {
        SelectedFile file=ProviderRead.read(resources->{
            SelectedFile result=new SelectedFile();result.uri=uri;result.name="";result.mime=getContentResolver().getType(uri);
            CancellationSignal cancellation=new CancellationSignal();resources.own(()->cancellation.cancel());
            android.database.Cursor cursor=resources.own(getContentResolver().query(uri,new String[]{OpenableColumns.DISPLAY_NAME,OpenableColumns.SIZE},null,null,null,cancellation));
            if(cursor!=null&&cursor.moveToFirst()){
                int displayName=cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME);
                if(displayName>=0)result.name=cursor.getString(displayName);
            }
            InputStream input=resources.own(getContentResolver().openInputStream(uri));if(input==null)throw new IOException("파일을 읽지 못했어요.");byte[] bytes=FileStore.bounded(input,FileStore.MAX_BYTES);
            if(kind.equals("image"))result.format="image";
            else{
                result.format=HostIntents.documentFormat(result.name,result.mime,bytes);
                if(result.format==null)throw new IOException("HWP·HWPX·HML·PDF 문서를 선택해 주세요.");
                if(formats!=null){
                    boolean accepted=false;
                    for(int i=0;i<formats.length();i++)if(result.format.equals(formats.optString(i))){accepted=true;break;}
                    if(!accepted)throw new IOException("이 열기 화면에서 지원하는 문서 형식을 선택해 주세요.");
                }
                result.name=HostIntents.nameWithExtension(result.name,result.format);
                if(result.format.equals("pdf"))result.mime="application/pdf";
            }
            FileStore.name(result.name);
            if(kind.equals("image"))validateImage(bytes);else ExportStore.validateDocumentForRead(bytes,result.format);
            result.size=bytes.length;
            if(!kind.equals("image")){
                // Where this document may live in shared storage. Guesses only; storageOriginal() below decides.
                result.sha=FileStore.sha(bytes);String documentId=null,data=null;
                try{if(android.provider.DocumentsContract.isDocumentUri(MainActivity.this,uri))documentId=android.provider.DocumentsContract.getDocumentId(uri);}catch(RuntimeException unknown){}
                try{android.database.Cursor path=resources.own(getContentResolver().query(uri,new String[]{"_data"},null,null,null,cancellation));if(path!=null&&path.moveToFirst()&&!path.isNull(0))data=path.getString(0);}catch(RuntimeException noColumn){}
                List<String> rootPaths=new ArrayList<>();for(File root:roots)rootPaths.add(root.getPath());
                result.candidates=HostIntents.storagePathCandidates(documentId,uri.getPath(),data,rootPaths);
            }
            return result;
        });
        if(destroyed)throw new IOException("문서가 닫혔어요.");
        File original=storageOriginal(file);if(original!=null)return record(original).put("uriKey",HostState.recentId("uri:"+uri));
        String token=selectedFiles.register(uri.toString(),file);return selectedRecord(token,file);
    }
    /**
     * The shared-storage file behind a picked or delivered document, when there provably is one: all-files access is granted, a candidate
     * path resolves inside a storage root, has the same format and size, and holds exactly the bytes the provider returned. Such a document
     * is opened as that file, so Save writes the original (baseline hash, backup and atomic replace as for any listed document).
     * Anything else (another app's private file, cloud documents, a mismatch) stays a read-only source that is saved as a copy.
     */
    private File storageOriginal(SelectedFile file){
        if(file.sha==null||file.candidates.isEmpty()||!Environment.isExternalStorageManager())return null;
        for(String candidate:file.candidates){
            try{
                File target=store.resolve(candidate);
                if(!target.isFile()||target.length()!=file.size||!documentFormat(target).equals(file.format))continue;
                if(FileStore.sha(store.read(target.getPath())).equals(file.sha))return target;
            }catch(Exception|OutOfMemoryError notThisOne){}
        }
        return null;
    }
    /**
     * Imports every TTF/OTF in a folder the user picked (and its subfolders, breadth first, bounded). One read grant for this call only;
     * nothing is linked or watched. Each file goes through the same FontStore validation and limits as a single import: an unreadable or
     * invalid file is counted and skipped, and the store limit stops the run without undoing what was already imported.
     */
    private JSONObject importFontFolder(Uri tree)throws Exception {
        if(fonts==null)throw new IOException("글꼴 저장소를 사용할 수 없어요.");
        final List<Uri> files=new ArrayList<>();
        final ArrayDeque<String> folders=new ArrayDeque<>();folders.add(android.provider.DocumentsContract.getTreeDocumentId(tree));
        int visited=0,legacy=0;
        while(!folders.isEmpty()&&visited<200&&files.size()<FontStore.MAX_FONTS*4){
            if(destroyed)throw new IOException("문서가 닫혔어요.");
            final String folder=folders.removeFirst();visited++;
            final Uri children=android.provider.DocumentsContract.buildChildDocumentsUriUsingTree(tree,folder);
            List<String[]> rows=ProviderRead.read(resources->{
                List<String[]> out=new ArrayList<>();CancellationSignal cancellation=new CancellationSignal();resources.own(()->cancellation.cancel());
                android.database.Cursor cursor=resources.own(getContentResolver().query(children,new String[]{"document_id","_display_name","mime_type"},null,null,null,cancellation));
                while(cursor!=null&&cursor.moveToNext()&&out.size()<2000)out.add(new String[]{cursor.getString(0),cursor.getString(1),cursor.getString(2)});
                return out;
            });
            for(String[] row:rows){
                if(row[0]==null||row[1]==null||row[1].startsWith("."))continue;
                if(android.provider.DocumentsContract.Document.MIME_TYPE_DIR.equals(row[2])){folders.addLast(row[0]);continue;}
                String lower=row[1].toLowerCase(Locale.ROOT);
                if(lower.endsWith(".hft")){legacy++;continue;}// Hancom's own pre-TrueType format: counted so the dialog can say why nothing was added
                if(lower.endsWith(".ttf")||lower.endsWith(".otf")||lower.endsWith(".ttc"))files.add(android.provider.DocumentsContract.buildDocumentUriUsingTree(tree,row[0]));
            }
        }
        final int before=fonts.list().size();int failed=0;boolean full=false;
        for(Uri file:files){
            if(destroyed)throw new IOException("문서가 닫혔어요.");
            try{byte[] bytes=readProviderBytes(file,FontStore.MAX_SOURCE_BYTES);fonts.importFonts(new ByteArrayInputStream(bytes));}
            catch(Exception error){
                if(error.getMessage()!=null&&error.getMessage().contains("한도")){full=true;break;}
                failed++;
            }
        }
        JSONObject result=new JSONObject(fonts.snapshot());
        result.put("folder",obj("found",files.size(),"added",fonts.list().size()-before,"failed",failed,"full",full,"hft",legacy));
        return result;
    }
    /** VIEW / EDIT / SEND with a content:// document. Keep just the latest request until Studio is ready. */
    private void handleIncoming(Intent intent){
        if(intent==null||!HostIntents.acceptableIncomingAction(intent.getAction()))return;
        Uri uri=intent.getData();
        if(uri==null){Object extra=intent.getParcelableExtra(Intent.EXTRA_STREAM);if(extra instanceof Uri)uri=(Uri)extra;}
        if(uri==null)return;
        final Uri document=uri;
        if(!HostIntents.acceptableIncomingScheme(document.getScheme())){event("hostError",JSONObject.quote("이 방식으로 전달된 파일은 열 수 없어요. 파일 앱의 공유 또는 '연결 프로그램'을 사용해 주세요."));return;}
        try{io.execute(()->{
            if(destroyed)return;
            if(pendingOpen!=null)skippedOpenRequests++;
            pendingOpen=document;
            event("openRequest",Boolean.TRUE);
        });}catch(RejectedExecutionException closing){}
    }
    private void takeOpenRequests(long request){
        Uri document=pendingOpen;int skipped=skippedOpenRequests;
        pendingOpen=null;skippedOpenRequests=0;
        if(document==null){replyOpenRequest(request,null,skipped);return;}
        String uriKey=HostState.recentId("uri:"+document);
        runOnUiThread(()->matchOpenSource(this,uriKey,"",matched->{
            if(matched){replyOpenRequest(request,null,skipped);return;}
            try{io.execute(()->{
                if(destroyed)return;
                try{
                    JSONObject file=registerSelection(document,"document",null);
                    String id=file.getString("id");
                    runOnUiThread(()->matchOpenSource(this,uriKey,id,alreadyOpen->replyOpenRequest(request,alreadyOpen?null:file,skipped)));
                }catch(OutOfMemoryError error){reply(request,null,"메모리가 부족해 전달받은 파일을 열지 못했어요.");}
                catch(Exception error){reply(request,null,(error.getMessage()==null?"전달받은 파일을 열지 못했어요.":error.getMessage())+" (단계: 받은 파일 확인)");}
            });}catch(RejectedExecutionException closing){reply(request,null,"앱을 닫는 중이에요.");}
        }));
    }
    private void replyOpenRequest(long request,JSONObject file,int skipped){
        if(skipped>0)runOnUiThread(()->{if(isLive(this))toast("함께 전달받은 문서 "+skipped+"개는 열지 않았어요.");});
        try{reply(request,obj("file",file==null?JSONObject.NULL:file,"skipped",skipped),null);}
        catch(JSONException invalid){reply(request,null,"전달받은 문서를 열지 못했어요.");}
    }
    private void pickerResult(int request,int result,Intent data){
        if(!isLive(this))return;
        if(request==303){final long id=filePickerRequest;final String kind=filePickerKind;final JSONArray formats=filePickerFormats;filePickerRequest=-1;filePickerFormats=null;if(id<0)return;if(result!=RESULT_OK||data==null||data.getData()==null){reply(id,null,null);return;}final Uri uri=data.getData();try{io.execute(()->{try{
            if(destroyed)return;
            reply(id,registerSelection(uri,kind,formats),null);
        }catch(OutOfMemoryError error){sessions.clear(this::releaseNewSource);reply(id,null,"메모리가 부족해 파일을 열지 못했어요. 원본은 변경하지 않았어요.");}catch(Exception error){reply(id,null,error.getMessage()==null?"선택한 파일을 읽지 못했어요.":error.getMessage());}});}catch(RejectedExecutionException closing){reply(id,null,"앱을 닫는 중이에요.");}return;}
        if(request==304){final long id=fontFolderRequest;fontFolderRequest=-1;if(id<0)return;if(result!=RESULT_OK||data==null||data.getData()==null){reply(id,null,null);return;}final Uri tree=data.getData();try{io.execute(()->{try{
            if(destroyed)return;
            reply(id,importFontFolder(tree),null);broadcastEvent("fontsChanged",Boolean.TRUE);
        }catch(OutOfMemoryError error){sessions.clear(this::releaseNewSource);reply(id,null,"메모리가 부족해 글꼴을 가져오지 못했어요.");}catch(Exception e){reply(id,null,e.getMessage()==null?"폴더의 글꼴을 가져오지 못했어요.":e.getMessage());}});}catch(RejectedExecutionException closing){reply(id,null,"앱을 닫는 중이에요.");}return;}
        if(request==302){final long id=fontPickerRequest;fontPickerRequest=-1;if(id<0)return;if(result!=RESULT_OK||data==null||data.getData()==null){reply(id,null,null);return;}final Uri uri=data.getData();try{io.execute(()->{try{if(destroyed)return;if(fonts==null)throw new IOException("글꼴 저장소를 사용할 수 없어요.");byte[] bytes=readProviderBytes(uri,FontStore.MAX_SOURCE_BYTES);if(destroyed)return;fonts.importFonts(new ByteArrayInputStream(bytes));reply(id,new JSONObject(fonts.snapshot()),null);broadcastEvent("fontsChanged",Boolean.TRUE);}catch(OutOfMemoryError error){sessions.clear(this::releaseNewSource);reply(id,null,"메모리가 부족해 글꼴을 가져오지 못했어요.");}catch(Exception e){reply(id,null,e.getMessage()==null?"글꼴을 가져오지 못했어요.":e.getMessage());}});}catch(RejectedExecutionException closing){reply(id,null,"앱을 닫는 중이에요.");}return;}
        if(request!=301)return;final long id=folderPickerRequest;folderPickerRequest=-1;
        // The root has already rejected results whose owning session no longer exists.
        if(result!=RESULT_OK||data==null||data.getData()==null){if(id>=0)reply(id,false,null);return;}
        final Uri tree=data.getData();
        try{io.execute(()->{try{if(destroyed)return;termux.connect(tree);if(id>=0)reply(id,true,null);broadcastEvent("foldersChanged",Boolean.TRUE);}catch(Exception e){if(id>=0)reply(id,null,e.getMessage()==null?"폴더를 연결하지 못했어요.":e.getMessage());else broadcastEvent("foldersChanged",Boolean.TRUE);}});}catch(RejectedExecutionException closing){}
    }
    private void dispose(){dispose(false);}
    private void dispose(boolean confirmedClose){
        if(destroyed)return;destroyed=true;visible=false;requests.removeSession(sessionId);scanStop.set(true);scanner.shutdownNow();
        if(printAdapter!=null){printAdapter.close();printAdapter=null;}
        for(AlertDialog dialog:new ArrayList<>(nativeDialogs))dialog.cancel();nativeDialogs.clear();
        try{io.execute(()->{if(confirmedClose&&!legacyTests)try{services.discardTabRecovery(tabId);}catch(IOException|RuntimeException kept){/* reappears as "복구 문서" at the next start */}blobs.clear();blobTimes.clear();documents.clear();pendingOpen=null;sessions.clear(this::releaseNewSource);closePdf();});}catch(RejectedExecutionException ignored){}
        io.shutdown();
        if(web!=null){web.removeJavascriptInterface("OfflineNative");if(web.getParent() instanceof android.view.ViewGroup)((android.view.ViewGroup)web.getParent()).removeView(web);web.destroy();web=null;}
    }
    }
}
