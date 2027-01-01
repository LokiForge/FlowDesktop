'use strict';
const $ = id => document.getElementById(id);
const web = window.chrome.webview;
const pages = ['节点','订阅','规则','日志','测试链接'];
let s, tab = 0, viewed = '', draft = '', decision = 'proxy', search = '', sorted = false;
let logs = [], filter = '全部', query = '', rate = {up:0, down:0}, pending, submitted = false;
const paths = {
  gear:'M10 2h4l.6 2.6 1.9.8L19 4l2 2.8-1.4 2.3.7 1.7L23 11v3l-2.7.5-.7 1.9 1.3 2.2-2.4 2.4-2.3-1.4-1.8.8L14 23h-4l-.5-2.6-1.8-.8L5.4 21 3 18.6l1.4-2.3-.8-1.9L1 14v-3l2.7-.4.7-1.9L3 6.4 5.4 4l2.3 1.4 1.8-.8z M16 12.5a4 4 0 1 1-8 0 4 4 0 1 1 8 0',
  link:'M10 13a5 5 0 0 0 7.5.5l3-3a5 5 0 1 0-7-7l-2 2M14 11a5 5 0 0 0-7.5-.5l-3 3a5 5 0 0 0 7 7l2-2',
  globe:'M22 12a10 10 0 1 1-20 0 10 10 0 1 1 20 0 M2 12h20 M4 6.5q8 3 16 0M4 17.5q8-3 16 0M12 2c-6 4-6 16 0 20 6-4 6-16 0-20',
  list:'M3 5h1m4 0h13M3 12h1m4 0h13M3 19h1m4 0h13', test:'M3 18a10 10 0 1 1 18 0H3 M12 14l5-6M6 11h.3M9 7h.3M14 6h.3M18 12h.3',
  plus:'M12 4v16M4 12h16',check:'M5 12l5 5L20 7',power:'M12 2v10 M6 5a9 9 0 1 0 12 0', down:'M12 3v18m-7-7 7 7 7-7',
  right:'M3 12h18m-7-7 7 7-7 7', left:'M21 12H3m7-7-7 7 7 7', direct:'M5 19 19 5M5 5h14v14',up:'M12 21V3m-7 7 7-7 7 7',
  del:'M3 6h18M6 6l1 15h10l1-15M10 10v7m4-7v7M9 6V3h6v3',
  copy:'M9 8h11v13H9zM5 16H3V3h11v2',edit:'M4 16 17 3l4 4L8 20l-5 1zM14 6l4 4',
  update:'M20 10A8 8 0 1 0 19 16M20 4v6h-6',import:'M4 14v6h16v-6M12 2v13m-5-5 5 5 5-5',
  lock:'M5 10h14v12H5zM8 10V6a4 4 0 0 1 8 0v4 M12 15v2',
  log:'M2 4h20v16H2z M6 8h.1M6 12h.1M6 16h.1M10 8h8M10 12h8M10 16h8',
  warning:'M12 2 1 21h22zM12 9v5m0 3v.2'
};
function esc(value) {
  return String(value??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
}
const icon = (key,cls='') => `<svg viewBox="0 0 24 24" aria-hidden="true" class="${cls}"><path d="${paths[key]}"/></svg>`;
const mark = (yes,cls='') => `<svg class="mark ${yes?'check':''} ${cls}" viewBox="0 0 24 24" aria-hidden="true"><circle cx="12" cy="12" r="10" fill="${yes?'currentColor':'none'}"/>${yes?'<path stroke="white" stroke-width="2.5" d="M7 12l3 3 7-7"/>':''}</svg>`;
const cut = (text,cls='') => `<span class="cut ${cls}" title="${esc(text)}">${esc(text)}</span>`;
function btn(action,label,glyph,cls='',index=-1,disabled=false) {
  return `<button data-act="${action}" data-index="${index}" title="${esc(label)}" aria-label="${esc(label)}" class="${cls}" ${disabled?'disabled':''}>${glyph?icon(glyph):''}${cls.includes('only')?'':esc(label)}</button>`;
}
const tool = (a,l,g,i=-1,d=false) => btn(a,l,g,'plain only',i,d);
const empty = (g,t,extra='') => `<div class="empty">${g?icon(g)+`<strong>${esc(t)}</strong>`:esc(t)}${extra}</div>`;
const segment = (items,key,active) => items.map((txt,i)=>`<button data-act="${key}" data-index="${i}" aria-pressed="${txt===active}">${esc(txt)}</button>`).join('');
const post = (action,data={}) => web.postMessage({action,...data});
const format = n => {
  let i=0;
  while(n>=1000 && i<4){n/=1000;i++}
  return `${Number(n.toFixed(i?1:0))} ${['B','KB','MB','GB','TB'][i]}/s`;
};
function go(index) {
  if(!s) return;
  if(index===2 && tab!==2){viewed=s.activePage;draft=''}
  if(tab===3 && index!==3) post('logs',{value:'hide'});
  tab=index;
  render();
  if(tab===3) post('logs',{value:'show'});
}
function linkHost(url){try{return new URL(url).host}catch{return '测试链接'}}
function dashboard(){
  const speeds=[['down','下载'],['up','上传']].map(([id,label])=>`<div class="stack"><small class="inline">${icon(id)}${label}</small><span id="${id}">${format(rate[id])}</span></div>`).join('');
  const help=s.online?'断开 TUN':s.nodes.length?'连接 TUN':'管理订阅';
  return `<div id="overview">
   <div class="stack"><button class="plain ${s.online?'green':''}" title="${help}" data-act="toggle">${mark(s.online)}${esc(s.status)}</button>
   ${cut(s.selection||'未选择节点','dim small')}</div>
   <div class="stack"><small class="inline">${icon('list')}当前规则</small>${cut(s.activePage)}</div>${speeds}
   </div><div class="inline orange small" id="warning" ${s.proxy?'':'hidden'}>${icon('warning')}系统代理仍在运行，部分流量可能继续使用原代理。</div><hr>` +
   (!s.nodes.length?empty('globe','暂无节点',btn('feeds','管理订阅','link','primary')):
   `<div class="row" id="toolbar">
   <input type="search" class="grow" placeholder="搜索节点" id="search" aria-label="搜索节点" value="${esc(search)}">
   <button class="plain blue" id="probe" title="${esc(s.testUrl)}" data-act="links">${icon('link')}${cut(linkHost(s.testUrl))}</button>
   <label class="inline"><input type="checkbox" id="sort" ${sorted?'checked':''}>按延迟排序</label>
   ${btn('test','测试延迟','test','',-1,s.busy)}</div><div class="list" id="nodes"></div>`);
}
function showNodes(){
  if(!$('nodes'))return;
  const wait = name=>s.delays?.[name] > 0?s.delays[name]:Infinity;
  const items=s.nodes.map((name,i)=>({name,i})).filter(r=>r.name.toLowerCase().includes(search.toLowerCase()));
  if(sorted) items.sort((a,b)=>wait(a.name)-wait(b.name));
  $('nodes').innerHTML=items.map(({name,i})=>{
    const active=name===s.selection, ms=s.delays?.[name];
    return `<button class="line" data-act="select" data-index="${i}" aria-pressed="${active}">${mark(active)}${cut(name,'grow')}
      <span class="${ms==null?'dim':ms>0?'':'orange'}">${ms==null?'未测试':ms>0?ms+' ms':'超时'}</span></button>`;
  }).join('')||empty('','没有匹配的节点');
}
function subscriptions(){
  const opts=[0,1,6,12,24].map(h=>`<option value="${h}" ${h===s.hours?'selected':''}>${h?'每 '+h+' 小时':'手动'}</option>`).join('');
  return `<div class="row"><label for="hours">自动更新</label><select id="hours">${opts}</select>
   <div class="grow"></div>${btn('updateAll','全部更新','update','',-1,!s.feeds.length)}
   ${btn('feedImport','从 v2rayN 导入','import')}${btn('addFeed','添加订阅','plus','primary')}</div>`+
  (s.feeds.length?`<div class="list">${s.feeds.map((f,i)=>`<div class="item">
    ${icon('link','lead')}<div class="stack grow">${cut(f.name,'bold')}<small>${f.count} 个节点 · 更新于 ${esc(f.updated)}</small></div>
    ${tool('feedUpdate','更新','update',i)}${tool('removeFeed','移除','del',i)}</div>`).join('')}</div>`:empty('link','暂无订阅'));
}
function links(){
  return `<div class="row"><strong class="inline grow">${icon('link')}测试链接</strong>${btn('addLink','添加链接','plus','primary')}</div>
   <div class="list">${s.links.map((url,i)=>`<div class="item"><button class="line grow" data-act="linkChoose" data-index="${i}" aria-pressed="${url===s.testUrl}">
   ${mark(url===s.testUrl)}${cut(url)}</button>${tool('editLink','编辑链接','edit',i)}
   ${tool('removeLink','删除链接','del',i,s.links.length<2)}</div>`).join('')}</div>`;
}
function rulePage(){return s.pages.find(p=>p.name===viewed)||s.pages.find(p=>p.name===s.activePage)}
function rules(){
  const page=rulePage();
  viewed=page.name;
  const active=viewed===s.activePage, edit=!['全局','直连'].includes(viewed), copy=edit&&viewed!=='绕过大陆';
  const timing=!active?'启用此方案后生效':s.online?'立即应用，并关闭受影响的旧连接':'连接时生效';
  const list=s.pages.map((p,i)=>`<button class="tab" data-index="${i}" data-act="viewPage" aria-pressed="${p.name===viewed}">${p.name===s.activePage?mark(true,'green'):''}${cut(p.name)}</button>`).join('');
  const opts=s.pages.map((p,i)=>`<option value="${i}" ${p.name===viewed?'selected':''}>${esc(p.name)}</option>`).join('');
  const header=`<div class="row pagebar"><div id="pages" class="inline grow">${list}</div><select id="allpages" title="所有方案" aria-label="所有方案">${opts}</select></div>
    <div class="row"><span class="grow dim">默认策略 · ${esc(page.mode)}</span>
    ${copy?tool('rename','重命名','edit')+tool('dropPage','删除方案','del',-1,active):''}
    ${edit?btn('duplicate','复制','copy'):''}
    ${active?`<span class="inline green">${mark(true)}已启用</span>`:btn('activatePage','启用','check','primary',-1,s.busy)}</div>`;
  if(!edit)return header+empty('lock','内置方案 · 只读',btn('duplicate','复制并编辑','copy'));
  function column(proxy){
    const name=proxy?'强制代理':'强制直连';
    const items=page.rules.map((r,i)=>({...r,i})).filter(r=>r.decision===(proxy?'proxy':'direct'));
    return `<div class="column"><div class="row"><strong class="grow inline" title="域名规则包含子域名，更具体的域名或网段优先。">${icon(proxy?'globe':'direct')}${name}</strong>
      <span class="dim">${items.length}</span></div><div class="list">${items.map(r=>`<div class="item">${cut(r.value,'grow')}
      ${tool('moveRule',(proxy?'改为直连':'改为代理')+'，'+timing,proxy?'right':'left',r.i,s.busy)}${tool('dropRule','移除规则','del',r.i,s.busy)}</div>`).join('')||empty('','暂无规则')}</div></div>`;
  }
  return header+`<div class="row"><input id="draft" class="grow" placeholder="域名、IP 或 CIDR 网段" value="${esc(draft)}">
    <div class="segments" id="decisions">${segment(['代理','直连'],'decision',decision==='proxy'?'代理':'直连')}</div>
    ${btn('addRule','添加','plus','primary',-1,s.busy||!draft.trim())}</div><div class="columns">${column(true)}${column(false)}</div>`;
}
function historyPage(){
 return `<div class="row"><div class="segments" id="filters">${segment(['全部','info','error'],'filter',filter)}</div>
 <input class="grow" type="search" id="query" value="${esc(query)}" placeholder="搜索应用、进程、PID、域名、IP 或规则">
 <span id="count" class="dim"></span>${tool('clearLogs','清空全部日志','del')}</div><div class="list" id="rows"></div>`;
}
function showLogs(){
  if(!$('rows'))return;
  const term=query.trim().toLowerCase();
  const rows=logs.filter(r=>(filter==='全部'||r.level===filter)&&[r.message,r.source,r.detail,r.level].some(a=>a.toLowerCase().includes(term)));
  $('count').textContent=rows.length+' 条';
  document.querySelector('[data-act="clearLogs"]').disabled=!logs.length;
  $('rows').innerHTML=rows.map(r=>`<div class="item log"><span class="time dim">${esc(r.time)}</span><span class="level ${r.level==='error'?r.target?'orange':'red':'dim'}">${esc(r.level)}</span>
    <div class="stack grow"><div>${r.source?`<b class="cut">${esc(r.source)}</b>`:''}${esc(r.message)}</div>${r.detail?`<small>${esc(r.detail)}</small>`:''}</div>
    ${r.target?`<button class="plain" data-act="copy" data-id="${esc(r.id)}" title="复制域名或 IP">${icon('copy')}</button>`:''}</div>`).join('')||empty('log',query?'没有匹配的日志':'暂无日志');
}
function render(){
 const active=document.activeElement;
 const focus=active?.id, caret=active?.selectionStart;
 const positions=$('view').dataset.tab===String(tab)?Array.from(document.querySelectorAll('.list'),el=>el.scrollTop):[];
 $('view').dataset.tab=String(tab);
 $('tabs').innerHTML=segment(pages,'nav',pages[tab]);
 $('view').className=tab===2?'rules':'';
 $('view').innerHTML=[dashboard,subscriptions,rules,historyPage,links][tab]();
 if(tab===0)showNodes();
 if(tab===3)showLogs();
 if(tab===2)document.querySelector('#pages [aria-pressed=true]')?.scrollIntoView({block:'nearest',inline:'nearest'});
 document.querySelectorAll('.list').forEach((el,i)=>el.scrollTop=positions[i]||0);
 if(focus && $(focus) && active!==$(focus)){
   $(focus).focus({preventScroll:true}); if(caret!=null)$(focus).setSelectionRange(caret,caret);
 }
 $('status').textContent=$('status').title=s.message;
 $('lamp').className=s.busy?'busy':s.failed?'error':s.online?'on':'';
 $('summary').textContent=`${s.activePage} · ${s.nodes.length} 个节点`;
 $('menu').innerHTML=btn('login','登录时启动',s.login?'check':'power')+
    (!s.current?btn('install',s.installed?'更新 TUN 服务…':'安装 TUN 服务…','plus','',-1,!s.nodes.length):'')+
    (s.installed?btn('uninstall','卸载 TUN 服务…','del'):'')+
    (s.current?btn('toggle',s.online?'断开 TUN':'连接 TUN','power','',-1,!s.nodes.length):'')+
    '<hr>'+btn('quit','退出 Flow','power');
}

function modal(title,content,accept,command,values={},destructive=false){
 const form=$('form');
 form.innerHTML=`<strong>${esc(title)}</strong>${content}<span id="issue" class="red" hidden></span>
   <div class="row"><button type="button" id="cancel">取消</button><button type="submit" class="${destructive?'danger':'primary'}">${esc(accept)}</button></div>`;
 $('cancel').onclick=()=>$('sheet').close();
 form.onsubmit=e=>{
   e.preventDefault();
   if(submitted||s.busy)return;
   const data={...values,...Object.fromEntries(new FormData(form))};
   pending={command,data};
   submitted=true;
   form.querySelector('[type=submit]').disabled=true;
   post(command,data);
 };
 $('sheet').showModal();
 form.querySelector('input')?.select();
}
$('sheet').onclose=()=>{$('form').textContent='';pending=null;submitted=false};
function ask(title,detail,label,cmd,args){modal(title,`<div class="dim">${esc(detail)}</div>`,label,cmd,args,true)}
function field(name,label,value='',type='text',required=true){
 return `<input aria-label="${esc(label)}" placeholder="${esc(label)}" autocomplete="off" type="${type}" name="${name}" value="${esc(value)}" maxlength="4096" ${required?'required':''}>`;
}
$('settings').innerHTML=icon('gear');
$('settings').onclick=()=>{$('menu').hidden=!$('menu').hidden};
document.addEventListener('keydown',e=>{
 if(e.key==='Escape')$('menu').hidden=true;
 if(!e.isComposing && e.key==='Enter' && e.target.id==='draft')document.querySelector('[data-act=addRule]').click();
 if(e.ctrlKey && /^[1-5]$/.test(e.key) && !$('sheet').open) go(Number(e.key)-1);
});
document.addEventListener('change',({target:t})=>{
 if(t.id==='hours')post('hours',{index:Number(t.value)});
 if(t.id==='allpages'){viewed=s.pages[t.value].name;draft='';render()}
 if(t.id==='sort'){sorted=t.checked;showNodes()}
});
document.addEventListener('input',({target:t})=>{
 if(t.id==='search'){search=t.value;showNodes()}
 if(t.id==='draft'){draft=t.value;document.querySelector('[data-act=addRule]').disabled=s.busy||!draft.trim()}
 if(t.id==='query'){query=t.value;showLogs()}
});
document.addEventListener('click',e=>{
 if(!e.target.closest('#settings'))$('menu').hidden=true;
 const b=e.target.closest('[data-act]');
 if(!b || !s)return;
 const a=b.dataset.act, i=Number(b.dataset.index), page=viewed;
 if(s.busy && !['nav','filter','quit','copy','links','feeds'].includes(a))return;
 const feed=s.feeds[i], item=rulePage()?.rules[i], url=s.links[i];
 switch(a){
  case 'nav':return go(i);
  case 'links':return go(4);
  case 'feeds':return go(1);
  case 'toggle':return s.nodes.length?post('toggle'):go(1);
  case 'select':if(s.selection!==s.nodes[i])post(a,{value:s.nodes[i]});return;
  case 'addFeed':return modal('添加订阅',field('input','HTTPS 订阅链接','','password')+field('value','订阅名称（可选）','','text',false)+field('agent','User-Agent（可选）','','text',false),'添加','feedAdd');
  case 'feedUpdate':return post(a,{index:i,value:feed.name});
  case 'removeFeed':return ask('移除订阅？','将同时移除此订阅下的节点，保留自定义分流规则。','移除','feedRemove',{index:i,value:feed.name});
  case 'addLink':case 'editLink':return modal(url?'编辑测试链接':'添加测试链接',field('input','https://example.com',url||''),'保存','linkSave',{value:url||''});
  case 'linkChoose':return post(a,{value:url});
  case 'removeLink':return ask('删除测试链接？',url,'删除','linkRemove',{value:url});
  case 'viewPage':viewed=s.pages[i].name;draft='';return render();
  case 'activatePage':return post(a,{page});
  case 'rename':case 'duplicate':{
   let name=page;
   if(a==='duplicate'){
     name=page+' 副本';let n=2;
     while(s.pages.some(p=>p.name===name))name=page+' 副本 '+(n++);
   }
   return modal(a==='rename'?'重命名方案':'复制方案',field('value','方案名称',name),a==='rename'?'保存':'复制',a==='rename'?'renamePage':'copyPage',{page});
  }
  case 'dropPage':return ask('删除「'+page+'」？','此方案的所有自定义规则也会删除。','删除','removePage',{page});
  case 'decision':decision=i?'direct':'proxy';return render();
  case 'addRule':return post('saveRule',{page,value:draft,decision});
  case 'dropRule':return ask('移除规则？',item.value,'移除','removeRule',{page,value:item.value});
  case 'moveRule':return post('saveRule',{page,value:item.value,decision:item.decision==='proxy'?'direct':'proxy'});
  case 'filter':filter=['全部','info','error'][i];return render();
  case 'clearLogs':return ask('清空全部日志？','所有分类的本地日志、连接记录和直连失败记录都会被删除，无法撤销。当前网络连接不受影响。','全部清空','clear');
  case 'copy':return post('copy',{value:b.dataset.id});
  default:post(a);
 }
});
web.addEventListener('message',({data})=>{
 switch(data.kind){
 case 'speed':
   rate=data;
   for(const key of ['up','down'])if($(key))$(key).textContent=format(rate[key]);
   break;
 case 'proxy':s.proxy=data.proxy;if($('warning'))$('warning').hidden=!s.proxy;break;
 case 'logs':logs=data.rows;showLogs();break;
 case 'feeds':go(1);break;
 case 'copied':{
   const el=Array.from(document.querySelectorAll('[data-id]')).find(x=>x.dataset.id===data.id);
   if(el){el.innerHTML=icon('check','green');setTimeout(()=>el.innerHTML=icon('copy'),1500)}
   break;
 }
 case 'state':{
    const completed=s?.busy && !data.busy;
    s=data;
    if(!s.online)rate={up:0,down:0};
    if(completed && !s.failed && s.result==='saveRule')draft='';
    if(completed && pending && submitted){
      if(s.failed){
       $('issue').hidden=false;$('issue').textContent=s.message;submitted=false;
       $('form').querySelector('[type=submit]').disabled=false;
      }else{
       if(['renamePage','copyPage'].includes(pending.command))viewed=pending.data.value.trim();
       if(pending.command==='clear')query='';
       $('sheet').close();
      }
    }
    render();
    break;
 }
 }
});
post('ready');
