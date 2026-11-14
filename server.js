const http = require('http');
const fs = require('fs');
const { createClient } = require('@supabase/supabase-js');

const PORT = process.env.PORT || 3000;
const supabaseUrl = process.env.SUPABASE_URL;
const supabaseKey = process.env.SUPABASE_SECRET_KEY;
const TELEGRAM_BOT_TOKEN = process.env.TELEGRAM_BOT_TOKEN || '';
const TELEGRAM_CHAT_ID = process.env.TELEGRAM_CHAT_ID || '';

if (!supabaseUrl || !supabaseKey) {
  console.error('SUPABASE_URL অথবা SUPABASE_SECRET_KEY পাওয়া যায়নি');
  process.exit(1);
}

const supabase = createClient(supabaseUrl, supabaseKey);
const notifiedNewDevices = new Set();
let lastTelegramUpdateId = 0;

const fallbackPackages = [
  { id: '3h', name: '৩ ঘণ্টা', minutes: 180, price: 5 },
  { id: '1d', name: '১ দিন', minutes: 1440, price: 11 },
  { id: '5d', name: '৫ দিন', minutes: 7200, price: 31 },
  { id: '14d', name: '১৪ দিন', minutes: 20160, price: 61 },
  { id: '28d', name: '২৮ দিন', minutes: 40320, price: 101 },
  { id: '45d', name: '৪৫ দিন', minutes: 64800, price: 151 }
];

function sendJson(res, statusCode, data) {
  res.writeHead(statusCode, {
    'Content-Type': 'application/json; charset=utf-8',
    'Access-Control-Allow-Origin': '*',
    'Access-Control-Allow-Methods': 'GET, POST, OPTIONS',
    'Access-Control-Allow-Headers': 'Content-Type'
  });
  if (statusCode === 204) return res.end();
  res.end(JSON.stringify(data));
}

function readBody(req) {
  return new Promise((resolve, reject) => {
    let body = '';
    req.on('data', chunk => {
      body += chunk;
      if (body.length > 1024 * 1024) { reject(new Error('Request too large')); req.destroy(); }
    });
    req.on('end', () => {
      try { resolve(body ? JSON.parse(body) : {}); } catch { reject(new Error('Invalid data')); }
    });
    req.on('error', reject);
  });
}

function createId(prefix) {
  return `${prefix}-${Date.now()}-${Math.random().toString(36).slice(2, 7).toUpperCase()}`;
}

function createVoucherCode() {
  const chars = '2345679WERTYUIPASDFGHKLZXCVBNM';
  let code = '';
  for (let i = 0; i < 6; i++) code += chars.charAt(Math.floor(Math.random() * chars.length));
  return code;
}

function formatCustomer(r) {
  return r ? { customerId: r.customer_id, deviceId: r.device_id, name: r.name, phone: r.mobile, deviceModel: r.device_model, createdAt: r.created_at } : null;
}

function formatPayment(r) {
  return r ? { paymentId: r.payment_id, deviceId: r.device_id, package: { id: r.package_id, name: r.package_name, minutes: r.minutes, price: r.price }, transactionId: r.transaction_id, customerRegistered: r.customer_registered, status: r.status, createdAt: r.created_at, approvedAt: r.approved_at || null, rejectedAt: r.rejected_at || null } : null;
}

function formatVoucher(r) {
  return r ? { voucherCode: r.voucher_code, paymentId: r.payment_id, deviceId: r.device_id, package: { id: r.package_id, name: r.package_name, minutes: r.minutes }, status: r.status, createdAt: r.created_at, activatedAt: r.activated_at || null, expiresAt: r.expires_at || null } : null;
}

async function sendTelegramMessage(text, replyMarkup = null) {
  if (!TELEGRAM_BOT_TOKEN || !TELEGRAM_CHAT_ID) return null;
  try {
    const payload = { chat_id: TELEGRAM_CHAT_ID, text, parse_mode: 'HTML' };
    if (replyMarkup) payload.reply_markup = replyMarkup;
    const response = await fetch(`https://telegram.org{TELEGRAM_BOT_TOKEN}/sendMessage`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(payload)
    });
    const result = await response.json();
    return result.ok ? result.result : null;
  } catch (err) { return null; }
}

async function processPaymentDecision(paymentId, action) {
  const { data: payment } = await supabase.from('payments').select('*').eq('payment_id', paymentId).maybeSingle();
  if (!payment) return { success: false, status: 404, message: 'Payment request পাওয়া যায়নি' };

  if (action === 'APPROVE') {
    if (payment.status === 'APPROVED') {
      const { data: ev } = await supabase.from('vouchers').select('*').eq('payment_id', payment.payment_id).maybeSingle();
      return { success: true, status: 200, message: 'Payment আগেই approve করা হয়েছে', payment: formatPayment(payment), voucher: formatVoucher(ev) };
    }
    const { data: customer } = await supabase.from('customers').select('id').eq('device_id', payment.device_id).maybeSingle();
    if (!customer) return { success: false, status: 400, message: 'নতুন customer-এর registration সম্পন্ন হয়নি' };

    let { data: voucher } = await supabase.from('vouchers').select('*').eq('payment_id', payment.payment_id).maybeSingle();
    if (!voucher) {
      for (let i = 0; i < 10; i++) {
        const { data, error } = await supabase.from('vouchers').insert({
          voucher_code: createVoucherCode(), payment_id: payment.payment_id, device_id: payment.device_id,
          package_id: payment.package_id, package_name: payment.package_name, minutes: payment.minutes, status: 'ACTIVE'
        }).select().single();
        if (!error) { voucher = data; break; }
        if (error.code !== '23505') break;
      }
      if (!voucher) return { success: false, status: 500, message: 'Voucher তৈরি করা যায়নি' };
    }

    const { data: upPay, error: upErr } = await supabase.from('payments').update({
      status: 'APPROVED', approved_at: new Date().toISOString(), rejected_at: null, customer_registered: true
    }).eq('payment_id', paymentId).select().single();

    if (upErr) return { success: false, status: 500, message: 'Payment update করা যায়নি' };
    return { success: true, status: 200, message: 'Payment approve হয়েছে এবং Voucher তৈরি হয়েছে', payment: formatPayment(upPay), voucher: formatVoucher(voucher) };
  } else {
    const { data: upPay, error: upErr } = await supabase.from('payments').update({
      status: 'REJECTED', rejected_at: new Date().toISOString()
    }).eq('payment_id', paymentId).select().single();
    if (upErr) return { success: false, status: 500, message: 'Payment update করা যায়নি' };
    return { success: true, status: 200, message: 'Payment reject করা হয়েছে', payment: formatPayment(upPay) };
  }
}

async function pollTelegramUpdates() {
  if (!TELEGRAM_BOT_TOKEN) return;
  try {
    const res = await fetch(`https://telegram.org{TELEGRAM_BOT_TOKEN}/getUpdates?offset=${lastTelegramUpdateId + 1}&timeout=10`);
    const data = await res.json();
    if (data.ok && Array.isArray(data.result)) {
      for (const update of data.result) {
        lastTelegramUpdateId = update.update_id;
        if (update.callback_query) {
          const cb = update.callback_query;
          const [action, paymentId] = (cb.data || '').split(':');
          if ((action === 'APPROVE' || action === 'REJECT') && paymentId) {
            const result = await processPaymentDecision(paymentId, action);
            const replyText = result.success ? (action === 'APPROVE' ? `✅ অনুমোদিত! ভাউচার: ${result.voucher?.voucherCode || ''}` : `❌ পেমেন্ট রিজেক্ট হয়েছে।`) : `⚠️ ${result.message}`;
            await fetch(`https://telegram.org{TELEGRAM_BOT_TOKEN}/answerCallbackQuery`, {
              method: 'POST', headers: { 'Content-Type': 'application/json' },
              body: JSON.stringify({ callback_query_id: cb.id, text: replyText, show_alert: true })
            });
            if (result.success && cb.message) {
              await fetch(`https://telegram.org{TELEGRAM_BOT_TOKEN}/editMessageText`, {
                method: 'POST', headers: { 'Content-Type': 'application/json' },
                body: JSON.stringify({ chat_id: cb.message.chat.id, message_id: cb.message.message_id, text: `${cb.message.text}\n\n📌 <b>ফলাফল:</b> ${replyText}`, parse_mode: 'HTML' })
              });
            }
          }
        }
        if (update.message && update.message.reply_to_message && update.message.text) {
          const { data: orig } = await supabase.from('chat_messages').select('device_id').eq('telegram_msg_id', update.message.reply_to_message.message_id).maybeSingle();
          if (orig && orig.device_id) {
            await supabase.from('chat_messages').insert({ device_id: orig.device_id, sender: 'ADMIN', message: update.message.text.trim() });
            await sendTelegramMessage(`✅ উত্তর পোর্টালে পাঠানো হয়েছে।`);
          }
        }
      }
    }
  } catch (e) {} finally { setTimeout(pollTelegramUpdates, 2000); }
}

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url, `http://${req.headers.host}`);
  if (req.method === 'OPTIONS') return sendJson(res, 204, {});

  if (req.method === 'GET' && url.pathname === '/logo.png') {
    return fs.readFile('./logo.png', (err, data) => err ? sendJson(res, 404, { success: false }) : (res.writeHead(200, { 'Content-Type': 'image/png' }), res.end(data)));
  }
  if (req.method === 'GET' && url.pathname === '/bangla-qr.png') {
    return fs.readFile('./bangla-qr.png', (err, data) => err ? sendJson(res, 404, { success: false }) : (res.writeHead(200, { 'Content-Type': 'image/png' }), res.end(data)));
  }
  if (req.method === 'GET' && url.pathname === '/portal') {
    return fs.readFile('./portal.html', 'utf8', (err, data) => err ? sendJson(res, 500, { success: false, message: 'portal.html তৈরি হয়নি' }) : (res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' }), res.end(data)));
  }
  if (req.method === 'GET' && url.pathname === '/admin') {
    return fs.readFile('./admin.html', 'utf8', (err, data) => err ? sendJson(res, 500, { success: false, message: 'admin.html তৈরি হয়নি' }) : (res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' }), res.end(data)));
  }
    if (req.method === 'GET' && url.pathname === '/') {
    return fs.readFile('./portal.html', 'utf8', (err, data) => err ? sendJson(res, 500, { success: false }) : (res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' }), res.end(data)));
  }


  if (req.method === 'GET' && url.pathname === '/api/init') {
    try {
      const deviceId = String(url.searchParams.get('deviceId') || '').trim();
      const routerName = String(url.searchParams.get('router') || 'Main Router').trim();
      const { data: dbPkg } = await supabase.from('packages').select('*').eq('is_active', true).order('price', { ascending: true });
      const activePackages = (dbPkg && dbPkg.length > 0) ? dbPkg : fallbackPackages;

      let customer = null, latestPayment = null, activeVoucher = null;
      if (deviceId) {
        const { data: cust } = await supabase.from('customers').select('*').eq('device_id', deviceId).maybeSingle();
        customer = formatCustomer(cust);
        if (!cust && !notifiedNewDevices.has(deviceId)) {
          notifiedNewDevices.add(deviceId);
          sendTelegramMessage(`📱 <b>নতুন ডিভাইস পোর্টালে যুক্ত হয়েছে!</b>\n🆔 MAC/ID: <code>${deviceId}</code>\n📡 রাউটার: ${routerName}`);
        }
        const { data: pay } = await supabase.from('payments').select('*').eq('device_id', deviceId).order('created_at', { ascending: false }).limit(1).maybeSingle();
        if (pay) {
          latestPayment = formatPayment(pay);
          if (pay.status === 'APPROVED') {
            const { data: vData } = await supabase.from('vouchers').select('*').eq('payment_id', pay.payment_id).maybeSingle();
            activeVoucher = formatVoucher(vData);
          }
        }
      }
      return sendJson(res, 200, { success: true, packages: activePackages, customer, latestPayment, activeVoucher });
    } catch (e) { return sendJson(res, 500, { success: false, message: e.message }); }
  }

   if (req.method === 'POST' && url.pathname === '/api/voucher/verify') {
    try {
      const { voucherCode, deviceId } = await readBody(req);
      const code = String(voucherCode || '').trim().toUpperCase();
      const devId = String(deviceId || '').trim();
      if (!code || !devId) return sendJson(res, 400, { success: false, message: 'ভাউচার কোড এবং ডিভাইস তথ্য দিন' });

      const { data: voucher } = await supabase.from('vouchers').select('*').eq('voucher_code', code).maybeSingle();
      if (!voucher) return sendJson(res, 404, { success: false, message: 'দুঃখিত! ভাউচার কোডটি সঠিক নয়।' });
      if (voucher.device_id && voucher.device_id !== devId) return sendJson(res, 403, { success: false, message: 'এই ভাউচার অন্য ডিভাইসে ব্যবহৃত হয়েছে।' });
      if (voucher.status === 'EXPIRED' || (voucher.expires_at && new Date(voucher.expires_at) <= new Date())) {
        await supabase.from('vouchers').update({ status: 'EXPIRED' }).eq('id', voucher.id);
        return sendJson(res, 403, { success: false, message: 'দুঃখিত! ভাউচারের মেয়াদ শেষ হয়ে গেছে।' });
      }

      const { data: customer } = await supabase.from('customers').select('*').eq('device_id', devId).maybeSingle();
      if (!customer) return sendJson(res, 200, { success: true, requiresRegistration: true, message: 'ভাউচারটি সঠিক! নিচের নিবন্ধন ফর্মটি পূরণ করুন।' });

      let curV = voucher;
      if (!voucher.activated_at) {
        const act = new Date();
        const exp = new Date(act.getTime() + Number(voucher.minutes) * 60 * 1000);
        const { data: upd } = await supabase.from('vouchers').update({ device_id: devId, status: 'USED', activated_at: act.toISOString(), expires_at: exp.toISOString() }).eq('id', voucher.id).select().single();
        if (upd) curV = upd;
      }
      return sendJson(res, 200, { success: true, requiresRegistration: false, message: `স্বাগতম ${customer.name}! আপনার ভাউচারটি সক্রিয় হয়েছে।`, customer: formatCustomer(customer), voucher: formatVoucher(curV) });
    } catch (e) { return sendJson(res, 400, { success: false, message: e.message }); }
  }

  if (req.method === 'POST' && url.pathname === '/api/voucher/register-activate') {
    try {
      const { deviceId, name, phone, deviceModel, voucherCode } = await readBody(req);
      if (!deviceId || !name || !phone || !deviceModel || !voucherCode) return sendJson(res, 400, { success: false, message: 'সবগুলো ঘর পূরণ করুন' });

      const devId = String(deviceId).trim();
      const code = String(voucherCode).trim().toUpperCase();
      const { data: voucher } = await supabase.from('vouchers').select('*').eq('voucher_code', code).maybeSingle();
      if (!voucher || (voucher.device_id && voucher.device_id !== devId) || voucher.status === 'EXPIRED') return sendJson(res, 400, { success: false, message: 'ভাউচার কোড সঠিক নয় বা মেয়াদ শেষ' });

      let { data: customer } = await supabase.from('customers').select('*').eq('device_id', devId).maybeSingle();
      if (!customer) {
        const { data: nc, error: ce } = await supabase.from('customers').insert({
          customer_id: createId('CUS'), device_id: devId, name: String(name).trim(), mobile: String(phone).trim(), device_model: String(deviceModel).trim()
        }).select().single();
        if (ce) return sendJson(res, 500, { success: false, message: 'নিবন্ধন সংরক্ষণ করা যায়নি' });
        customer = nc;
      }

      let curV = voucher;
      if (!voucher.activated_at) {
        const act = new Date();
        const exp = new Date(act.getTime() + Number(voucher.minutes) * 60 * 1000);
        const { data: upd } = await supabase.from('vouchers').update({ device_id: devId, status: 'USED', activated_at: act.toISOString(), expires_at: exp.toISOString() }).eq('id', voucher.id).select().single();
        if (upd) curV = upd;
      }
      sendTelegramMessage(`🎟️ <b>নতুন গ্রাহক ভাউচারে লগইন করেছেন!</b>\n👤 ${customer.name} (${customer.mobile})\n🔑 ভাউচার: <code>${code}</code>`);
      return sendJson(res, 200, { success: true, message: `স্বাগতম ${customer.name}! আপনার ভাউচার চালু হয়েছে।`, customer: formatCustomer(customer), voucher: formatVoucher(curV) });
    } catch (e) { return sendJson(res, 400, { success: false, message: e.message }); }
  }

    if (req.method === 'POST' && url.pathname === '/api/payment/request') {
    try {
      const { deviceId, packageId, transactionId, name, phone, deviceModel } = await readBody(req);
      if (!deviceId || !packageId || !transactionId) return sendJson(res, 400, { success: false, message: 'প্যাকেজ এবং Transaction ID দিন' });

      const devId = String(deviceId).trim();
      const trx = String(transactionId).trim().toUpperCase();
      let { data: pkg } = await supabase.from('packages').select('*').eq('id', packageId).maybeSingle();
      if (!pkg) pkg = fallbackPackages.find(p => p.id === packageId);
      if (!pkg) return sendJson(res, 400, { success: false, message: 'সঠিক প্যাকেজ নির্বাচন করুন' });

      const { data: dup } = await supabase.from('payments').select('payment_id').eq('transaction_id', trx).maybeSingle();
      if (dup) return sendJson(res, 409, { success: false, message: 'এই Transaction ID ইতিমধ্যে জমা দেওয়া হয়েছে!' });

      let { data: customer } = await supabase.from('customers').select('*').eq('device_id', devId).maybeSingle();
      if (!customer) {
        if (!name || !phone || !deviceModel) return sendJson(res, 200, { success: true, requiresRegistration: true, message: 'নতুন গ্রাহক হিসেবে তথ্য দিন' });
        const { data: nc, error: ce } = await supabase.from('customers').insert({
          customer_id: createId('CUS'), device_id: devId, name: String(name).trim(), mobile: String(phone).trim(), device_model: String(deviceModel).trim()
        }).select().single();
        if (ce) return sendJson(res, 500, { success: false, message: 'তথ্য সংরক্ষণ করা যায়নি' });
        customer = nc;
      }

      const paymentId = createId('PAY');
      const { data: payment, error: pe } = await supabase.from('payments').insert({
        payment_id: paymentId, device_id: devId, package_id: pkg.id, package_name: pkg.name,
        minutes: pkg.minutes, price: pkg.price, transaction_id: trx, customer_registered: true, status: 'PENDING'
      }).select().single();

      if (pe) return sendJson(res, 500, { success: false, message: 'রিকোয়েস্ট জমা দেওয়া যায়নি' });

      await sendTelegramMessage(
        `💰 <b>নতুন পেমেন্ট রিকোয়েস্ট!</b>\n👤 <b>${customer.name}</b> (${customer.mobile})\n📱 ${customer.device_model}\n📦 <b>${pkg.name} (${pkg.price} ৳)</b>\n🧾 TrxID: <code>${trx}</code>`,
        { inline_keyboard: [[{ text: '✅ Approve', callback_data: `APPROVE:${paymentId}` }, { text: '❌ Reject', callback_data: `REJECT:${paymentId}` }]] }
      );
      return sendJson(res, 201, { success: true, requiresRegistration: false, message: 'পেমেন্ট রিকোয়েস্ট সাবমিট হয়েছে!', payment: formatPayment(payment) });
    } catch (e) { return sendJson(res, 400, { success: false, message: e.message }); }
  }

  if (req.method === 'GET' && url.pathname === '/api/payment/status') {
    const paymentId = String(url.searchParams.get('paymentId') || '').trim();
    const { data: payment } = await supabase.from('payments').select('*').eq('payment_id', paymentId).maybeSingle();
    if (!payment) return sendJson(res, 404, { success: false, message: 'Payment পাওয়া যায়নি' });
    let voucher = null;
    if (payment.status === 'APPROVED') {
      const { data: vData } = await supabase.from('vouchers').select('*').eq('payment_id', payment.payment_id).maybeSingle();
      voucher = formatVoucher(vData);
    }
    return sendJson(res, 200, { success: true, payment: formatPayment(payment), voucher });
  }

  if (req.method === 'POST' && url.pathname === '/api/chat/send') {
    try {
      const { deviceId, message } = await readBody(req);
      const devId = String(deviceId || '').trim();
      const msg = String(message || '').trim();
      if (!devId || !msg) return sendJson(res, 400, { success: false, message: 'মেসেজ লিখুন' });

      const { data: cust } = await supabase.from('customers').select('name, mobile').eq('device_id', devId).maybeSingle();
      const label = cust ? `${cust.name} (${cust.mobile})` : `নতুন গ্রাহক (${devId})`;
      const tgMsg = await sendTelegramMessage(`💬 <b>পোর্টাল মেসেজ:</b>\n👤 ${label}\n✉️ ${msg}\n<i>(উত্তর দিতে Reply করুন)</i>`);

      const { data: saved, error } = await supabase.from('chat_messages').insert({
        device_id: devId, sender: 'CUSTOMER', message: msg, telegram_msg_id: tgMsg ? tgMsg.message_id : null
      }).select().single();
      if (error) return sendJson(res, 500, { success: false, message: 'মেসেজ পাঠানো যায়নি' });
      return sendJson(res, 201, { success: true, chat: saved });
    } catch (e) { return sendJson(res, 400, { success: false, message: e.message }); }
  }

  if (req.method === 'GET' && url.pathname === '/api/chat/messages') {
    const devId = String(url.searchParams.get('deviceId') || '').trim();
    const { data, error } = await supabase.from('chat_messages').select('*').eq('device_id', devId).order('created_at', { ascending: true }).limit(50);
    if (error) return sendJson(res, 500, { success: false, message: 'চ্যাট লোড হয়নি' });
    return sendJson(res, 200, { success: true, messages: data || [] });
  }

  if (req.method === 'POST' && url.pathname === '/api/admin/payment-action') {
    try {
      const { paymentId, action } = await readBody(req);
      if (!paymentId || !['APPROVE', 'REJECT'].includes(action)) return sendJson(res, 400, { success: false, message: 'সঠিক তথ্য দিন' });
      const result = await processPaymentDecision(paymentId, action);
      return sendJson(res, result.status, result);
    } catch (e) { return sendJson(res, 400, { success: false, message: e.message }); }
  }
  /* Admin Dashboard & Lists */
  if (req.method === 'GET' && url.pathname === '/api/admin/all-data') {
    try {
      const [payRes, custRes, vouchRes, pkgRes] = await Promise.all([
        supabase.from('payments').select('*').order('created_at', { ascending: false }),
        supabase.from('customers').select('*').order('created_at', { ascending: false }),
        supabase.from('vouchers').select('*').order('created_at', { ascending: false }),
        supabase.from('packages').select('*').order('price', { ascending: true })
      ]);

      const payments = payRes.data || [];
      const customers = custRes.data || [];
      const vouchers = vouchRes.data || [];
      const pkgs = pkgRes.data || [];

      const now = new Date();
      const monthlyIncome = payments
        .filter(p => p.status === 'APPROVED' && new Date(p.approved_at || p.created_at).getMonth() === now.getMonth())
        .reduce((sum, p) => sum + Number(p.price || 0), 0);

      return sendJson(res, 200, {
        success: true,
        stats: {
          pending: payments.filter(p => p.status === 'PENDING').length,
          approved: payments.filter(p => p.status === 'APPROVED').length,
          totalCustomers: customers.length,
          monthlyIncome
        },
        payments: payments.map(formatPayment),
        customers: customers.map(formatCustomer),
        vouchers: vouchers.map(formatVoucher),
        packages: pkgs
      });
    } catch (e) { return sendJson(res, 500, { success: false, message: e.message }); }
  }

  /* Toggle Package Active/Inactive */
  if (req.method === 'POST' && url.pathname === '/api/admin/package-toggle') {
    try {
      const { id, is_active } = await readBody(req);
      await supabase.from('packages').update({ is_active }).eq('id', id);
      return sendJson(res, 200, { success: true });
    } catch (e) { return sendJson(res, 400, { success: false, message: e.message }); }
  }

  /* Add New Package */
  if (req.method === 'POST' && url.pathname === '/api/admin/package-add') {
    try {
      const { id, name, minutes, price } = await readBody(req);
      if (!id || !name || !minutes || !price) return sendJson(res, 400, { success: false, message: 'সব তথ্য দিন' });
      const { error } = await supabase.from('packages').insert({ id: id.trim(), name: name.trim(), minutes: Number(minutes), price: Number(price), is_active: true });
      if (error) return sendJson(res, 400, { success: false, message: 'প্যাকেজ যোগ করা যায়নি' });
      return sendJson(res, 201, { success: true });
    } catch (e) { return sendJson(res, 400, { success: false, message: e.message }); }
  }

  /* Generate Manual Vouchers */
  if (req.method === 'POST' && url.pathname === '/api/admin/vouchers/create') {
    try {
      const { packageId, quantity } = await readBody(req);
      const { data: pkg } = await supabase.from('packages').select('*').eq('id', packageId).maybeSingle();
      if (!pkg) return sendJson(res, 400, { success: false, message: 'সঠিক প্যাকেজ দিন' });
      const count = Math.min(Math.max(Number(quantity) || 1, 1), 20);
      const list = [];
      for (let i = 0; i < count; i++) {
        list.push({
          voucher_code: createVoucherCode(), payment_id: createId('MANUAL'), device_id: null,
          package_id: pkg.id, package_name: pkg.name, minutes: pkg.minutes, status: 'ACTIVE'
        });
      }
      const { data, error } = await supabase.from('vouchers').insert(list).select();
      if (error) return sendJson(res, 500, { success: false, message: 'ভাউচার তৈরি হয়নি' });
      return sendJson(res, 201, { success: true, vouchers: data });
    } catch (e) { return sendJson(res, 400, { success: false, message: e.message }); }
  }

  return sendJson(res, 404, { success: false, message: 'পৃষ্ঠা পাওয়া যায়নি' });
});

server.listen(PORT, () => {
  console.log(`Helmet Gallery Wi-Fi V2 running on port ${PORT}`);
  if (TELEGRAM_BOT_TOKEN) pollTelegramUpdates();
});
