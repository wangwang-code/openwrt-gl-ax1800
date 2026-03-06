# 记录 

# 严禁用root用户编译

# 硬盘至少50G 内存1G+

# py 2 用pyenv配置全局

# 部分源码404后会重定向到南京大学镜像站，注意是否能过bot检测

# 同步OpenWRT各个组件的源代码
`./scripts/feeds update -a && ./scripts/feeds install -a`

# 下载各类组件（可选，建议跑一遍，缺环境这时能发现，不预先跑不影响最终编译，会自动补的）
`make download`

# 生成编译配置

`make menuconfig`
```
Target System = Qualcomm Atheros IPQ60xx
Subtarget = Generic
Target Profile = ZN M2
```
**`【Firmware】 –> 【ath11k Board-Specific Overrides】 = ath11k-wifi-cmiot-ax18.............. board-2.bin Overrides for CMIOT AX18`**

【LuCI】 –> 【3. Applications】
```
luci-app-cpufreq：CPU性能优化调节 （节能&燃）
luci-app-autoreboot：定时重启（更没必要）
luci-app-ttyd：TTYD终端 （没必要都ssh）
luci-app-turboacc：TurboACC网络加速 （推荐）
luci-app-mwan3 （多wan叠加需要，该版本web应用容易卡mwan3，重启就行，经典死锁）
```

高通相关的出错一直重跑错误模块，经典A需要B，A比B先编

```
优先跑通qca，再跑全局
make package/qca/qca-ssdk/compile V=s
make package/qca/qca-ssdk-shell/compile V=s
```

# 单线程先跑着看环境等等
`make V=s`

# 多线程盲跑加速用这个
`make -j$(nproc)`



