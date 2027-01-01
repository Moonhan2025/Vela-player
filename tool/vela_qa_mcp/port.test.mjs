import {Server} from 'node:http';
import {test} from 'node:test';
import assert from 'node:assert/strict';
import {mockNas} from './mock_nas.mjs';

test('retry a Fetch-blocked dynamic port without publishing a dead URL',async t=>{
  t.after(()=>mockNas({action:'stop'}));
  const address=Server.prototype.address;
  let inject=true;
  t.mock.method(Server.prototype,'address',function(){
    const info=address.call(this);
    if(inject && info){inject=false; return {...info,port:6667};}
    return info;
  });
  const s=await mockNas({action:'start'});
  assert.notEqual(s.port,6667);
  assert.equal((await fetch(s.embyUrl+'/System/Info/Public')).status,200);
});

test('stop retrying when all ephemeral ports are unusable',async t=>{
  t.after(()=>mockNas({action:'stop'}));
  t.mock.method(Server.prototype,'address',()=>({port:10080}));
  await assert.rejects(mockNas({action:'start'}),{code:'no_http_port'});
  assert.equal((await mockNas({action:'status'})).running,false);
});
