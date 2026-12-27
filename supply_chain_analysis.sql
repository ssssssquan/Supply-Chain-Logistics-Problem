---------- Supply Chain Logistics Problem

----- 业务问题
--1. 当前历史分配下，整体履约成本（仓储+运费）及结构？
--2. 哪些仓库触达产能瓶颈？哪些仓库走高价路径？
--3. 产品-工厂适配是否迫使高价路线？
--4. VMI 客户与普通客户单位履约成本差异？
--5. 满足硬约束重分配，节约空间多大？

----- 指标口径
--1. 单订单仓储成本（Warehousing Cost） = Unit_quantity × WhCosts.Unit_Cost （白话：订单数量 × 该订单当前所属仓库的单位仓储成本）
--2. 单订单运费（Freight Cost） = 按 当前工厂→目的港 + 重量区间 匹配 FreightRates 费率（白话：起点工厂到终点港口，加上货物重量落在哪个区间，去费率表里找对应价格）
--3. 订单总履约成本 = 仓储成本 + 运费
--4. 仓库负荷率（Warehouse Load Rate） = 分配订单数（或总货量，二选一统一）÷ WhCapacities.Daily_Capacity（白话：这个仓库接的活占它每天最多能干多少的比例）
--5. 单位货量履约成本 = 总履约成本 ÷ 总发货数量
--6. 高成本订单 = 同品类（或同产品）中单位履约成本高于中位数
--7. 约束合规标记 = 产品可生产 + 工厂港口连通 + VMI不冲突（产能单列溢出标记）

----- 其他条件
-- 数据集为单日订单，不考虑跨日库存、提前期、缺货罚金、关税；
-- 订单总数 9,215 > 19 厂日产能合计(5,791)因此产能作为软约束/溢出风险处理，不宣称重分配后严格不超限；
-- 运费匹配按当前分配工厂到目的港 + 重量区间；区间边界按 >=Min_Weight AND <=Max_Weight，并先检查区间重叠导致的一单多费率。




CREATE OR REPLACE VIEW OrderList AS
SELECT * FROM read_csv_auto('OrderList.csv');

CREATE OR REPLACE VIEW FreightRates AS
SELECT * FROM read_csv_auto('FreightRates.csv');

CREATE OR REPLACE VIEW PlantPorts AS
SELECT * FROM read_csv_auto('PlantPorts.csv');

CREATE OR REPLACE VIEW ProductsPerPlant AS
SELECT * FROM read_csv_auto('ProductsPerPlant.csv');

CREATE OR REPLACE VIEW VmiCustomers AS
SELECT * FROM read_csv_auto('VmiCustomers.csv');

CREATE OR REPLACE VIEW WhCapacities AS
SELECT * FROM read_csv_auto('WhCapacities.csv');

CREATE OR REPLACE VIEW WhCosts AS
SELECT * FROM read_csv_auto('WhCosts.csv');

------第一阶段：准备、核查阶段
--准备列名查看，避免错误引用
DESCRIBE OrderList;
DESCRIBE WhCapacities;
DESCRIBE WhCapacities;
DESCRIBE FreightRates;
DESCRIBE WhCosts;
DESCRIBE ProductsPerPlant;
DESCRIBE PlantPorts;
DESCRIBE VmiCustomers;

-----发现plantports表格错误，多出十个column，查看表格具体结构发现是吧表头当作值
SELECT *
FROM read_csv_auto('PlantPorts.csv', header = true)
LIMIT 5;
-----创建新的view，做一个处理后的plantports
CREATE OR REPLACE VIEW PlantPorts_Clean AS
SELECT
  "Plant Code" AS plant_code,
  "Port" AS port
FROM read_csv_auto('PlantPorts.csv', header = true)
WHERE "Plant Code" <> 'Plant Code';
-----检查是否还有错误
SELECT *
FROM PlantPorts_Clean
LIMIT 5;


---核实“是否单日”“是否全发 PORT09”“总订单数 vs 总产能”
SELECT MIN("order date") as min_d, MAX("order date") as max_d
from orderlist;

select "destination port" 
from orderlist 
group by 1;

select count(*),count(distinct "Order ID") from orderlist;
select sum("daily capacity"),count(*) from whcapacities;
--总订单量为9215单（且无重复订单），大于19个仓库的总Capacity5791，所以capacity是软约束，不然当日订单会有近2000单无法处理





------第二阶段：数据探查、质量校验
--各表行数 了解7张表的数据量，避免后续join时数据量过大
select 'orderlist' as tbl, count(*) as cnt from orderlist
union select 'FreightRates', count(*) from freightrates
union select 'PlantPorts', COUNT(*) FROM PlantPorts
union select 'ProductsPerPlant', COUNT(*) FROM ProductsPerPlant
union select 'VmiCustomers', COUNT(*) FROM VmiCustomers
union select 'WhCapacities', COUNT(*) FROM WhCapacities
union select 'WhCosts', COUNT(*) FROM WhCosts;
--检查重要列是否存在空值
select count(*) filter (where "Order id" is null),
count(*) filter (where "product id" is null),
count(*) filter (where "plant code" is null),
count(*) filter (where "destination port" is null),
count(*) filter (where "unit quantity" is null or "unit quantity" <= 0),--unit quantity can't o be 0 or -
count(*) filter (where Weight is null or Weight <= 0) as bad_weight--weight can't be 0 or -
from orderlist;
--跑完上述代码发现bad_weight有两个， 下一步找出这两条数据
SELECT * FROM OrderList WHERE Weight IS NULL OR Weight <= 0;
--OrderList 发现 2 条 Weight = 0 但 "Unit quantity" > 0 的记录（客户 V55555555_5、V555555_6，产品 1,699,946、1,658,528，工厂 PLANT03 → 目的港 PORT09）。
--判断为重量字段缺失而非真实零重量。处理：保留订单与仓储成本计算，标记 weight_anomaly_flag；运费匹配阶段不按 0 重量兜底，单独标记并排除/备注



------ Question1 整体的履约成本和结构是多少？
---仓储成本
CREATE OR REPLACE VIEW order_warehouse AS
SELECT
  o."Order ID" AS order_id,
  o."Customer" AS customer,
  o."Product ID" AS product_id,
  TRIM(o."Plant Code") AS plant_code,
  o."Destination Port" AS dest_port,
  o."Service Level" AS service_level,
  o."Unit quantity" AS unit_qty,
  o."Weight" AS weight,
  w."Cost/unit" AS unit_warehouse_cost,
  o."Unit quantity" * w."Cost/unit" AS warehouse_cost
FROM OrderList o
LEFT JOIN WhCosts w
  ON TRIM(o."Plant Code") = TRIM(w.WH);

SELECT COUNT(*) AS total_orders,
       COUNT(warehouse_cost) AS matched_cost
FROM order_warehouse;
--total_order和matched_cost都为9215，说明每一个订单都有对应的仓储成本


--估算运费：weight*rate；因为一条订单可能匹配多个档位或者承运商，我们只取运输成本最低的那个，防止重复计算。
CREATE OR REPLACE VIEW order_freight AS
SELECT
  o."Order ID" AS order_id,
  MIN(
    TRY_CAST(f.rate AS DOUBLE)   --可以看到f.rate是STR，所以要先转换为DOUBLE进行运算
    * o.Weight
  ) AS est_freight
FROM OrderList o
JOIN PlantPorts_Clean pp
  ON o."Plant Code" = pp.plant_code
JOIN FreightRates f
  ON pp.port = f.orig_port_cd
 AND o."Destination Port" = f.dest_port_cd
 AND o."Service Level" = f.svc_cd
 AND o.Weight >= f.minm_wgh_qty
 AND o.Weight <= f.max_wgh_qty
WHERE o.Weight > 0      --把那两个bad_weight先排除掉
GROUP BY 1;
SELECT COUNT(*) AS orders_with_freight,
       ROUND(SUM(est_freight), 2) AS total_freight
FROM order_freight;

--现在仓储成本和运费估算都有了，开始计算履约成本：仓储成本+运费成本（“起点港 + 目的港 + 服务水平 + 重量区间”作为constraints去运费表找报价）
CREATE OR REPLACE VIEW order_cost_base AS
SELECT
  w.*,
  COALESCE(f.est_freight, 0) AS freight_cost,
  w.warehouse_cost + COALESCE(f.est_freight, 0) AS total_cost ----避免运费成本是null，导致同时忽略了该订单的仓储成本
FROM order_warehouse w
LEFT JOIN order_freight f
  ON w.order_id = f.order_id;

SELECT
  COUNT(*) AS total_orders,
  ROUND(SUM(warehouse_cost), 2) AS total_warehouse,
  ROUND(SUM(freight_cost), 2) AS total_freight,
  ROUND(SUM(total_cost), 2) AS total_cost
FROM order_cost_base;
---total order是9215，总仓储成本15,633,221.91，总运费62,851.64，履约成本15,696,073.55。

SELECT
  ROUND(SUM(warehouse_cost) / SUM(total_cost), 4) AS warehouse_share,
  ROUND(SUM(freight_cost) / SUM(total_cost), 4) AS freight_share,
  COUNT(*) FILTER (WHERE freight_cost = 0) AS zero_freight_orders
FROM order_cost_base;
--------Q1回答：履约成本：15,696,073.55，其中仓储成本为15,633,221.91，运费成本62,851.64；
--------成本结构：仓储成本：99.60%；运费成本：0.40%。其中没匹配上运费或bad_weight的一共有856条，部分工厂只映射到PORT01等无报价港口。



------Q2:那些仓库达到产能瓶颈？哪些仓库走的是高价路径？
---仓库健康度 + 负荷率
SELECT
  b.plant_code,
  COUNT(*) AS order_cnt,     -- 该仓库承担订单数
  SUM(b.unit_qty) AS total_qty,    -- 总发货数量
  ROUND(SUM(b.warehouse_cost), 2) AS total_warehouse_cost,
  ROUND(SUM(b.freight_cost), 2) AS total_freight_cost,
  ROUND(SUM(b.total_cost), 2) AS total_cost,
  ROUND(SUM(b.total_cost) / SUM(b.unit_qty), 4) AS unit_cost,    -- 该仓库单位货量履约成本
  c."Daily Capacity" AS daily_capacity,
  ROUND(COUNT(*) * 1.0 /c."Daily Capacity", 2) AS load_rate,    -- 负荷率 = 订单数/日产能
  CASE
    WHEN load_rate > 1 THEN '超负荷'
    WHEN load_rate < 0.3 THEN '低负荷'
    ELSE '正常'
  END AS status     -----如果超过1则该仓库超负荷运转，低于0.3则低负荷
FROM order_cost_base b
LEFT JOIN WhCapacities c  ----left join对应上每个仓库的日产能
  ON b.plant_code = c."Plant ID"
GROUP BY b.plant_code, c."Daily Capacity"
ORDER BY load_rate DESC;
-----得出：plant3、8、12、9超负荷工作，plant16正常但单位成本极高，其余的为低负荷；当日仅7个plants有订单

-----查看每个有订单的plant的订单分配以及占比
SELECT
  plant_code,
  COUNT(*) AS order_cnt,
  ROUND(COUNT(*) * 1.0 / 9215, 4) AS order_share
FROM order_cost_base
GROUP BY plant_code
ORDER BY order_cnt DESC;
-----得出：plant3承担了92.69%的订单，是绝对主力

---Q2回答：Plant3、8、9、12触达产能瓶颈；
---Plant 16属于高单位履约成本（2.1479/件）+高运费占比（全表的88.95%），且订单量仅占比1.88%，是明显的运费驱动的高价路径；
---其次是Plant12，单位履约成本0.7768/件，仓储成本占其总成本的99.6%，属于仓储成本驱动的高价路径。






--------Q3:产品-工厂适配，是否迫使高价路径？
---查看哪些产品只有1个工厂可以生产，哪些产品有多个选择
WITH flex AS (
  SELECT "Product ID" AS pid, COUNT(DISTINCT "Plant Code") AS plant_cnt
  FROM ProductsPerPlant
  GROUP BY 1
)
SELECT
  CASE WHEN f.plant_cnt = 1 THEN '单一来源（仅1厂可产）' ELSE '多工厂可产' END AS product_type,
  COUNT(*) AS order_cnt,
  ROUND(SUM(b.total_cost) / SUM(b.unit_qty), 4) AS unit_cost
FROM order_cost_base b
LEFT JOIN flex f ON b.product_id = f.pid
GROUP BY 1;
----Q3回答：单一来源以及多工厂可产的单位履约成本相差仅为0.0177/件，因此产品-工厂适配并没有迫使走高价路径；
----但单一来源的产品占比近7成，属于硬约束，可重新分配的订单占3成左右。





----Q4：VMI客户与普通客户单位履约成本差异是多少？
SELECT
  CASE WHEN v."Customers" IS NOT NULL THEN 'VMI客户' ELSE '普通客户' END AS customer_type,
  COUNT(*) AS order_cnt,
  ROUND(SUM(b.total_cost) / SUM(b.unit_qty), 4) AS unit_cost
FROM order_cost_base b
LEFT JOIN (select distinct Customers from VmiCustomers) v   -----VmiCustomers 里同一个客户可能对应多个工厂/多行记录,避免重复
  ON b.customer = v."Customers"
GROUP BY 1;
----Q4回答：履约成本差异为：0.5382-0.5194 = 0.0188/件，0.0188/0.5382= 3.49%。
----因此VMI 客户单位成本比普通客户低约 3.5%，客户类型不是成本差异主要原因。





------Q5：满足硬约束重分配，节约空间多大？
----首先把订单、可生产替代工厂、替代工厂成本三张表连接，只保留有更便宜工厂可选择的产品；同时一单若有多个便宜候选，只留下最便宜的
WITH alt AS (
  SELECT
    b.order_id, b.unit_qty, b.unit_warehouse_cost AS cur_cost, MIN(w."Cost/unit") AS best_alt_cost
  FROM order_cost_base b
  JOIN ProductsPerPlant p ON b.product_id = p."Product ID"
  JOIN WhCosts w ON p."Plant Code" = w.WH
  WHERE w."Cost/unit" < b.unit_warehouse_cost
  GROUP BY 1, 2, 3
)
SELECT
  COUNT(*) AS reallocatable_orders,    -----可重新分配的订单数
  ROUND(SUM((cur_cost - best_alt_cost) * unit_qty), 2) AS max_saving   ------最多可以省下的成本
FROM alt;
-----Q5回答：可优化订单2885单（31.31%），理论最大节约仓储成本 165,526.51，约占总仓储成本 1.06%、总履约成本 1.05%。 
-----假设全部换到最便宜合规工厂方案可行时的最高节省成本