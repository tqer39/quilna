import { encode } from "./crypto.mjs";
export function nativeLoginPage(binding) {
  const nonce = encode(crypto.getRandomValues(new Uint8Array(18)));
  // binding contains only validated 43-character base64url strings.
  const body = `<!doctype html><html lang="ja"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>積み木テキストのアプリにログイン</title>
<style nonce="${nonce}">*{box-sizing:border-box}body{margin:0;padding:24px;font-family:system-ui,-apple-system,sans-serif;color:#20373c;background:#f8f7f2;line-height:1.8}main{max-width:540px;margin:8vh auto;padding:24px;border:1px solid #d8ded8;border-radius:14px;background:#fffefb}h1{margin:0;font-size:1.75rem;line-height:1.4}.tag{margin-top:0;font-size:.9rem;color:#52666a}button{min-height:48px;padding:10px 16px;border:1px solid #47746c;border-radius:8px;background:#47746c;color:#fff;font:inherit;cursor:pointer}button:disabled{background:#eef0f4;color:#52666a;cursor:default}button:focus-visible{outline:3px solid #1d4ed8;outline-offset:3px}</style></head><body><main>
<p class="tag">アプリにログイン</p><h1>積み木テキスト</h1><p>Googleで本人確認をして、操作中のアプリへ戻ります。本人確認にはIDとメールだけを使います。</p>
<p>この操作では記事・教材・回答履歴を送信しません。AIの実送信と課金は無効です。</p>
<button id="login">Googleでアプリにログイン</button><p id="status" role="status"></p></main>
<script nonce="${nonce}">const binding=${JSON.stringify(binding)},button=document.querySelector('#login'),status=document.querySelector('#status');
button.addEventListener('click',async()=>{button.disabled=true;status.textContent='本人確認を開始しています。';try{
const s=await fetch('/api/auth/status',{credentials:'same-origin',cache:'no-store',redirect:'error'});if(!s.ok)throw Error();const session=await s.json();if(!session.available||typeof session.csrfToken!=='string')throw Error();
const r=await fetch('/api/auth/start',{method:'POST',credentials:'same-origin',cache:'no-store',redirect:'error',headers:{'Content-Type':'application/json','X-CSRF-Token':session.csrfToken},body:JSON.stringify({native:binding})});if(!r.ok)throw Error();const data=await r.json(),url=new URL(data.authorizationUrl);if(url.origin!=='https://accounts.google.com'||url.pathname!=='/o/oauth2/v2/auth')throw Error();location.assign(url.href);
}catch{status.textContent='ログインを開始できません。アプリへ戻り、接続設定を確認してください。';button.disabled=false;}});</script></body></html>`;
  return new Response(body, {
    headers: {
      "Content-Type": "text/html; charset=utf-8",
      "Cache-Control": "no-store",
      "X-Content-Type-Options": "nosniff",
      "Referrer-Policy": "no-referrer",
      "Content-Security-Policy": `default-src 'none'; script-src 'nonce-${nonce}'; style-src 'nonce-${nonce}'; connect-src 'self'; base-uri 'none'; frame-ancestors 'none'; form-action 'none'`,
    },
  });
}
