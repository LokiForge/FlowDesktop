// In-memory transport for rendering the embedded interface with test data only.
const demoTransport = new EventTarget(), sent = [];
window.chrome ??= {};
window.chrome.webview = demoTransport;
const receive = data => demoTransport.dispatchEvent(new MessageEvent('message',{data}));
const testNodes=['香港 · 01','香港 · 02','日本 · 东京','日本 · 大阪','新加坡 · 01','新加坡 · 02','美国 · 洛杉矶','美国 · 西雅图','英国 · 伦敦','德国 · 法兰克福','澳大利亚 · 悉尼','加拿大 · 多伦多'];
const stateExample = {
  kind:'state', online:true, status:'TUN 已连接', installed:true, current:true,
  proxy:false, login:false, busy:false, failed:false, message:'节点已选择',
  nodes:testNodes, selection:testNodes[0], delays:Object.fromEntries(testNodes.map((n,i)=>[n,[39,52,61,57,93,101,152,168,215,234,0,192][i]])),
  hours:12, activePage:'绕过大陆',pages:[{name:'绕过大陆',mode:'绕过大陆',rules:[
    {value:'photos.example.org',decision:'proxy'}, {value:'192.168.0.0/16',decision:'direct'},
    {value:'video.example.org',decision:'proxy'}, {value:'office.example.cn',decision:'direct'}]},
    {name:'全局',mode:'全局',rules:[]},{name:'直连',mode:'直连',rules:[]}],
  links:['https://www.gstatic.com/generate_204','https://cp.cloudflare.com/generate_204'],
  testUrl:'https://www.gstatic.com/generate_204', feeds:[{name:'示例订阅',count:12,updated:'12-18 09:30'}]
};
const exampleLogs=[
  {time:'14:31:23',id:'1',message:'www.example.org',level:'info',source:'msedge.exe',detail:'代理 · 香港 · 01 · MATCH',target:'www.example.org'},
  {time:'14:31:18',id:'2',message:'office.example.cn:443',level:'error',source:'chrome.exe',detail:'直连失败 · TCP · DOMAIN-SUFFIX · 连接超时',target:'office.example.cn'},
  {time:'14:31:09',id:'3',message:'节点已选择',level:'info',source:'',detail:'',target:''}];
demoTransport.postMessage=cmd=>{
 sent.push(cmd);
 if(cmd.action==='ready'){
   receive(stateExample);
   receive({kind:'speed',down:3860000,up:82600});
 } else if(cmd.action==='logs'&&cmd.value==='show') receive({kind:'logs',rows:exampleLogs});
};
window.addEventListener('load',()=>{
 const assert=(ok,reason)=>{if(!ok)throw new Error(reason)};
 const click=(action,i=0)=>document.querySelectorAll('[data-act="'+action+'"]')[i].click();
 const ix=Number(location.hash.slice(1)||0);
 if(ix===9){
  assert($('nodes').children.length===12,'nodes');
  click('select',1);assert(sent.at(-1).value===testNodes[1],'choose node');
  $('sort').click();assert($('nodes').lastChild.textContent.includes('超时'),'sort');
  $('search').value='香港';$('search').dispatchEvent(new Event('input',{bubbles:true}));assert($('nodes').children.length===2,'query');
  click('nav',1);click('addFeed');assert($('form').querySelector('input').type==='password','masked');$('cancel').click();
  click('nav',2);
  const move=()=>document.querySelector('[data-act=moveRule]');
  assert(move().title.includes('立即应用'),'active rule');
  click('moveRule');assert(sent.at(-1).decision==='direct'&&sent.at(-1).value==='photos.example.org','move');
  receive({...stateExample,busy:true});assert(move().disabled,'disable while applying');
  receive({...stateExample,online:false});assert(move().title.includes('连接时生效'),'offline rule');
  receive({...stateExample,activePage:'全局'});assert(move().title.includes('启用此方案后生效'),'inactive rule');
  receive(stateExample);
  click('viewPage',1);assert(!document.querySelector('#draft'),'readonly');click('activatePage');assert(sent.at(-1).page==='全局','activate');
  click('nav',3);click('filter',2);assert($('count').textContent==='1 条','logs');
  click('nav',4);click('linkChoose',1);assert(sent.at(-1).value===stateExample.links[1],'test links');
  click('nav',0);receive({...stateExample,nodes:['<svg onload=alert(1)>'],selection:'',feeds:[]});
  assert(!$('nodes').querySelector('[onload]'),'text only');
  receive({...stateExample,nodes:[],selection:'',feeds:[]});click('feeds');assert(tab===1,'empty links');
  document.body.dataset.check='passed';
 } else if(ix===5) receive({...stateExample,online:false,status:'等待订阅',message:'就绪',nodes:[],selection:'',feeds:[]});
 else if(ix) click('nav',ix);
});
