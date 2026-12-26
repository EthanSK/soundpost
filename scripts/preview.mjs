#!/usr/bin/env node
import {createServer} from 'node:http'
import {readFile,realpath} from 'node:fs/promises'
import {watch} from 'node:fs'
import {fileURLToPath} from 'node:url'
import {resolve,extname} from 'node:path'
const root=await realpath(fileURLToPath(new URL('../docs',import.meta.url)))
const clients=new Set()
const types={'.svg':'image/svg+xml','.png':'image/png','.html':'text/html; charset=utf-8','.css':'text/css','.js':'text/javascript','.woff2':'font/woff2'}
let timer
watch(root,{recursive:true},()=>{clearTimeout(timer);timer=setTimeout(()=>{for(const c of clients)c.write('data: reload\n\n')},140)})
createServer(async(req,res)=>{
  try{
    const path=decodeURIComponent(new URL(req.url,'http://localhost').pathname)
    if(path==='/events'){res.writeHead(200,{'content-type':'text/event-stream'});res.write(': connected\n\n');clients.add(res);res.on('close',()=>clients.delete(res));return}
    const file=await realpath(resolve(root,'.'+(path==='/'?'/index.html':path)))
    if(!file.startsWith(root+'/')) throw Error()
    const data=await readFile(file)
    res.setHeader('Content-Type',types[extname(file)]||'application/octet-stream')
    res.end(extname(file)==='.html'?data.toString().replace('</body>',"<script>new EventSource('/events').onmessage=()=>location.reload()</script></body>"):data)
  }catch{res.writeHead(404);res.end()}
}).listen(48763,'127.0.0.1',()=>console.log('http://127.0.0.1:48763/'))
