# -*- coding: utf-8 -*-
"""用 pywinauto 对豆包设置里的同一个开关试 TogglePattern。

※ 结论先写在这里，避免后来者重复踩：**这个判据不成立**。
  hand.ps1 的 invoke 取 pattern 顺序是 Invoke → Toggle → SelectionItem；实测那个开关的
  acts 只有 value,toggle（无 invoke），所以 hand 调的已经是 TogglePattern.Toggle()，
  与 pywinauto 的 .toggle() 是同一个 COM 方法。换库只能证明"两个调用者一样"，
  证不出"谁错了"。能分开责任的是换数据源（控件自报状态 / 注册表 / DOM），
  见 bench\\toggle_target.ps1 的阳性对照与论文 8.18。
  本文件保留，作为"这条路上走过、以及为什么走不通"的记录。

目的：分清"客户端不支持 UIA 开关"与"取 pattern / 投递方式有问题"。
判据不看像素，看 UIA 自己报的 ToggleState（调用前后各读一次），外加注册表里
HKCU\\...\\Run 是否真被写入（这是与界面无关的地面真值）。

用法：
  python probe_toggle_pywinauto.py -Handle 348456106 -Mode tree
  python probe_toggle_pywinauto.py -Handle 348456106 -Mode toggle -Label 开机自动启动 -Out out.json
"""
import argparse
import json
import time
import winreg
from pywinauto import Desktop

TOGGLE_PATTERN_ID = 10015


def ms(t0):
    return int((time.time() - t0) * 1000)


def run_keys():
    out = {}
    for hive, name in ((winreg.HKEY_CURRENT_USER, 'HKCU'), (winreg.HKEY_LOCAL_MACHINE, 'HKLM')):
        sub = r'Software\Microsoft\Windows\CurrentVersion\Run'
        try:
            k = winreg.OpenKey(hive, sub)
        except FileNotFoundError:
            continue
        for i in range(winreg.QueryInfoKey(k)[1]):
            n, v, _ = winreg.EnumValue(k, i)
            if 'oubao' in n or 'oubao' in str(v) or '豆包' in n:
                out[f'{name}\\{n}'] = v
    return out


def ct(el):
    try:
        return el.element_info.control_type or ''
    except Exception:
        return ''


def nm(el):
    try:
        return el.window_text() or ''
    except Exception:
        return ''


def rect(el):
    try:
        r = el.rectangle()
        return [r.left, r.top, r.right, r.bottom]
    except Exception:
        return None


def toggle_pattern(el):
    """拿 TogglePattern，拿不到返回 None（这就是'不支持'）。"""
    try:
        p = el.element.GetCurrentPattern(TOGGLE_PATTERN_ID)
        if p is None:
            return None
        from comtypes.gen import UIAutomationClient as UIAc
        return p.QueryInterface(UIAc.IUIAutomationTogglePattern)
    except Exception:
        return None


def state_of(el):
    tp = toggle_pattern(el)
    if tp is None:
        return None
    try:
        return int(tp.CurrentToggleState)  # 0=Off 1=On 2=Indeterminate
    except Exception as ex:
        return 'ERR:' + str(ex)[:60]


def invoke_by_name(w, name, log, t0, exact=False):
    for el in w.descendants(control_type='Button'):
        n = nm(el)
        if (n == name) if exact else (name in n):
            try:
                el.invoke()
                log.append(['invoke ' + n[:24], ms(t0)])
                return True
            except Exception as ex:
                log.append(['invoke 失败 ' + n[:20], str(ex)[:60]])
                return False
    return False


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('-Handle', type=int, required=True)
    ap.add_argument('-Mode', default='tree', choices=['tree', 'toggle'])
    ap.add_argument('-Label', default='开机自动启动')
    ap.add_argument('-Tab', default='通用')
    ap.add_argument('-Out', default='')
    a = ap.parse_args()

    t0 = time.time()
    res = {'handle': a.Handle, 'mode': a.Mode, 'log': []}
    w = Desktop(backend='uia').window(handle=a.Handle)
    res['title'] = w.window_text()
    time.sleep(1.2)  # Chromium 的 a11y 树是懒开的，首轮常只有根

    # 1. 开设置：侧栏收起时先展开
    res['opened'] = invoke_by_name(w, '设置', res['log'], t0, exact=True)
    if not res['opened']:
        if invoke_by_name(w, '展开侧栏', res['log'], t0):
            time.sleep(0.8)
            res['opened'] = invoke_by_name(w, '设置', res['log'], t0, exact=True)
    time.sleep(1.5)

    # 2. 面板存活判据
    alive = False
    for el in w.descendants(control_type='Edit'):
        if '搜索设置' in nm(el):
            alive = True
            break
    if not alive:
        for el in w.descendants():
            if nm(el) == '搜索设置':
                alive = True
                break
    res['panel_alive'] = alive

    # 3. 切到目标分类
    res['tab_clicked'] = invoke_by_name(w, a.Tab, res['log'], t0, exact=True) if alive else False
    time.sleep(1.2)

    # 4. 枚举：谁能真拿到 TogglePattern
    t1 = time.time()
    labels, toggles, pat_fail = [], [], 0
    total = 0
    for el in w.descendants():
        total += 1
        n = nm(el)
        c = ct(el)
        if n == a.Label:
            labels.append({'name': n, 'type': c, 'rect': rect(el)})
        if c in ('Button', 'CheckBox', 'RadioButton', 'Custom'):
            tp = toggle_pattern(el)
            if tp is None:
                pat_fail += 1
                continue
            toggles.append({'name': n, 'type': c, 'state': state_of(el), 'rect': rect(el),
                            'aid': getattr(el.element_info, 'automation_id', '')})
    res['nodes'] = total
    res['toggle_supported'] = len(toggles)
    res['toggle_unsupported'] = pat_fail
    res['label_hits'] = labels
    res['toggles'] = toggles
    res['enumMs'] = ms(t1)

    # 5. 按几何挑标签右边那条
    target = None
    if labels and toggles and labels[0]['rect']:
        lr = labels[0]['rect']
        ly = (lr[1] + lr[3]) / 2
        best = None
        for t in toggles:
            r = t['rect']
            if not r:
                continue
            if abs((r[1] + r[3]) / 2 - ly) <= 20 and r[0] >= lr[2] - 4:
                d = r[0] - lr[2]
                if best is None or d < best[0]:
                    best = (d, t)
        if best:
            target, res['picked_by'] = best[1], 'label-geometry'
    if target is None and toggles:
        target, res['picked_by'] = toggles[0], 'first-toggle'

    if a.Mode == 'tree' or target is None:
        res['elapsedMs'] = ms(t0)
        out = json.dumps(res, ensure_ascii=False, indent=2)
        print(out)
        if a.Out:
            open(a.Out, 'w', encoding='utf-8').write(out)
        return

    # 6. 真调用：前后各读一次 ToggleState，外加注册表
    res['target'] = target
    res['state_before'] = target['state']
    res['run_before'] = run_keys()
    el = None
    for cand in w.descendants():
        if rect(cand) == target['rect'] and ct(cand) == target['type']:
            el = cand
            break
    if el is None:
        res['toggle_error'] = 'target-not-refound'
    else:
        tp = toggle_pattern(el)
        t2 = time.time()
        try:
            tp.Toggle()
            res['toggle_ms'] = ms(t2)
            res['toggle_returned'] = 'ok'
        except Exception as ex:
            res['toggle_error'] = str(ex)[:160]
        time.sleep(1.2)
        res['state_after'] = state_of(el)
        res['run_after'] = run_keys()
        res['changed'] = res['state_after'] != res['state_before']
        if res['changed']:
            try:
                toggle_pattern(el).Toggle()
                time.sleep(0.8)
                res['state_revert'] = state_of(el)
            except Exception as ex:
                res['revert_error'] = str(ex)[:160]
            res['run_final'] = run_keys()

    res['elapsedMs'] = ms(t0)
    out = json.dumps(res, ensure_ascii=False, indent=2)
    print(out)
    if a.Out:
        open(a.Out, 'w', encoding='utf-8', errors='replace').write(out)


if __name__ == '__main__':
    main()