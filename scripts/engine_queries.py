"""Seeded PROC SQL workloads. See docs/engine-testing.md for the DuckDB cases."""
from dataclasses import dataclass
import random


@dataclass(frozen=True)
class Case:
    name: str
    sql: str
    # All output fields are doubles except these zero-based character fields.
    strings: tuple = ()


# Field order is explicit because the reference database imports native rows.
TABLES = {
    "lines": ("id oid k flag status ship qty price disc tax amt odd tag label2", (12, 13)),
    "orders": ("oid cid placed priority", ()),
    "buyers": ("cid segment", ()),
    "edges": ("oid seq even k weight code", (5,)),
}


def setup(rows, seed):
    # Exercise sparse keys, many-to-one and expanding joins, long repeated
    # strings, skew, ties, ordinary numeric missing and unmatched outer rows.
    rng = random.Random(seed)
    buckets = rng.choice([7, 17, 31])
    stride = rng.choice([2, 3, 5])
    period = rng.choice([11, 17, 23])
    orders = (rows + stride - 1) // stride
    return f"""libname o '.';
data o.lines;
  length id oid k flag status ship qty price disc tax amt odd 8 tag label2 $64;
  do id=1 to {rows};
    oid=ceil(id/{stride}); k=mod(id,{buckets}); flag=mod(id,3); status=mod(oid,2);
    ship=mod(id,100); qty=1+mod(id,13); price=mod(73*id,997)+1;
    disc=mod(id,4)/16; tax=mod(id,5)/32; amt=mod(id,43)-19;
    if mod(id,{period})=0 then amt=.;
    odd=2*mod(id,41)+1;
    tag='A'; if mod(id,7)=0 then tag='B'; if mod(id,13)=0 then tag='C';
    label2='north'; if mod(oid,3)=0 then label2='south';
    output;
  end;
run;
data o.orders;
  length oid cid placed priority 8;
  do oid=1 to {orders};
    cid=mod(oid,79)+1; placed=mod(oid,97); priority=mod(oid,5); output;
  end;
run;
data o.buyers;
  length cid segment 8;
  do cid=1 to 79; segment=mod(cid,3); output; end;
run;
data o.edges;
  length oid seq even k weight 8 code $64;
  do oid=1 to {orders + 7};
    even=2*mod(oid,41); k=mod(oid,{buckets}); weight=mod(oid,23);
    code='A'; if mod(oid,7)=0 then code='B';
    if mod(oid,5) ne 0 then do;
      seq=1; output;
      if mod(oid,4)=0 then do; seq=2; weight=.; output; end;
    end;
  end;
run;
"""


CHAIN = ("o.lines l join o.orders r on l.oid=r.oid "
         "join o.buyers b on r.cid=b.cid")

# Explicit ordering makes complete row comparisons meaningful even on ties.
FIXED = (
    Case("group_expression", """select k,sum(qty) as units,sum(qty+2) as adjusted,
        avg(qty) as typical from o.lines group by k order by k"""),
    Case("tpch_q1", """select flag,status,sum(qty) as units,sum(price) as gross,
        sum(price*(1-disc)) as net,sum(price*(1-disc)*(1+tax)) as charge,
        avg(qty) as meanqty,avg(price) as meanprice,avg(disc) as rebate,count(*) as n
        from o.lines where ship<=91 group by flag,status order by 1,2"""),
    Case("tpch_q3", f"""select l.oid,sum(l.price*(1-l.disc)) as revenue,r.placed,r.priority
        from {CHAIN} where b.segment=1 and r.placed<65 and l.ship>30
        group by l.oid,r.placed,r.priority order by revenue desc,3,1,4"""),
    Case("two_strings", """select tag,label2,count(*) as n from o.lines
        group by tag,label2 order by 1,2""", (0, 1)),
    Case("key_holes", """select l.id,e.seq from o.lines l join o.edges e
        on l.odd=e.even and l.k=e.k order by 1,2"""),
    Case("filter_only", """select status,sum(qty) as units from o.lines
        where flag ne 0 group by status order by 1"""),
    Case("large_values", """select oid,id,sum(price*5000000000) as total,count(*) as n
        from o.lines group by oid,id order by 1,2"""),
    Case("h2o_string", """select tag,sum(amt) as total from o.lines
        group by tag order by 1""", (0,)),
    Case("h2o_means", """select k,avg(price) as a,avg(qty) as b,avg(amt) as c
        from o.lines group by k order by 1"""),
    Case("h2o_six", """select tag,label2,id,k,flag,status,sum(amt) as total,count(*) as n
        from o.lines group by tag,label2,id,k,flag,status order by 1,2,3,4,5,6""", (0, 1)),
    Case("h2o_left", """select l.id,e.seq,e.weight from o.lines l left join o.edges e
        on l.oid=e.oid order by 1,2"""),
    Case("expanded", """select l.k,e.seq,sum(l.qty*e.weight) as total,count(*) as n
        from o.lines l join o.edges e on l.oid=e.oid join o.orders r on e.oid=r.oid
        where r.priority>0 group by l.k,e.seq having count(e.weight)>0
        order by total desc,1,2"""),
    Case("distinct_sort", """select distinct k,qty,flag from o.lines
        where amt is not null order by 2 desc,1,3"""),
)


@dataclass(frozen=True, kw_only=True)
class Remerge(Case):
    # SQLite returns one row per group. Supply an equivalent window or
    # join there to independently verify the SAS detail rows.
    reference_sql: str


NESTED_PERF = (
    Case("distinct_counts", """select k,count(distinct amt) as na,count(distinct tag) as nt,
        count(*) as nr,sum(price) as sx from o.lines where ship>4 group by k
        having count(distinct tag)>1 order by 1 desc"""),
    Case("nested_in", """select a.id from (select l.id,l.oid from o.lines l where l.qty>5) a
        where a.oid in (select e.oid from o.edges e where e.oid in
        (select r.oid from o.orders r where r.priority=1)) order by 1"""),
    Case("scalar_lookup", """select l.id,(select count(distinct e.seq) from o.edges e
        where e.oid=l.oid) as n from o.lines l where l.k>2 order by 1"""),
    Remerge("remerge", """select id,k,price,sum(price) as s,count(distinct tag) as nt
        from o.lines group by k order by 1""",
        reference_sql="""select id,l.k,price,t.s,t.nt from o.lines l join
            (select k,sum(price) s,count(distinct tag) nt from o.lines group by k) t
            on l.k=t.k order by 1"""),
    Remerge("joined_remerge", """select l.id,e.seq,count(distinct e.weight) as n,sum(l.price) as sx
        from o.lines l left join o.edges e on l.oid=e.oid where l.qty>1 group by l.k
        having count(distinct e.weight)>1 order by 1,2""",
        reference_sql="""with j as (select l.id,l.k,e.seq,e.weight,l.price from o.lines l
            left join o.edges e on l.oid=e.oid where l.qty>1)
            select j.id,j.seq,t.n,t.s from j join (select k,count(distinct weight) n,
            sum(price) s from j group by k having count(distinct weight)>1) t
            on j.k=t.k order by 1,2"""),
)

NESTED = NESTED_PERF + (
    Case("global_counts", """select count(distinct oid) as noid,count(distinct tag) as nt,
        count(distinct mod(id,7)) as nm from o.lines"""),
    Case("empty_counts", """select count(distinct amt) as n,count(*) as nr,sum(qty) as sx
        from o.lines where id<0"""),
    Case("empty_unique", "select count(distinct tag) as n from o.lines where id<0"),
    Case("not_in", """select l.id from o.lines l where l.oid not in
        (select e.oid from o.edges e where e.weight>3) order by 1"""),
    Case("correlated_in", """select l.id from o.lines l where l.oid in
        (select e.oid from o.edges e where e.k=l.k) order by 1"""),
    Case("anti_join", """select l.id from o.lines l where not exists
        (select * from o.edges e where l.oid=e.oid and l.k=e.k) order by 1"""),
    Case("having_scalar", """select k,avg(price) as av from o.lines group by k
        having avg(price)>(select avg(price) from o.lines) order by 1"""),
    Case("char_lookup", """select a.id,(select b.tag from o.lines b where b.id=a.id) as txt
        from o.lines a where a.tag in (select e.code from o.edges e where e.seq=1)
        order by 1""", (1,)),
    Case("empty_exists", """select l.id from o.lines l where exists
        (select * from o.edges e where e.oid<0) order by 1"""),
    Case("scalar_filter", """select l.id,(select max(e.weight) from o.edges e where e.oid=l.oid) as m
        from o.lines l where l.price>(select avg(price) from o.lines) order by 1"""),
    Case("scalar_empty", """select l.id,(select r.placed from o.orders r where r.oid<0) as d
        from o.lines l order by 1"""),
    Case("scalar_detail", """select l.id,(select r.placed from o.orders r where l.oid=r.oid) as d
        from o.lines l order by 1"""),
    Case("inline_join", """select l.id,t.s from o.lines l join
        (select k,sum(price) as s from o.lines group by k) t on l.k=t.k order by 1"""),
    Case("inline_filter", """select a.k,a.n from (select k,count(distinct oid) as n
        from o.lines group by k) a where a.n>1 order by 1"""),
    Case("semi_count", """select l.k,count(distinct l.id) as n from o.lines l where exists
        (select 1 from o.edges e where e.oid=l.oid) group by l.k order by 1"""),
    Remerge("all_columns", "select * from o.lines group by k having price=max(price) order by id",
        (12, 13), reference_sql="""select * from o.lines l where price=
            (select max(price) from o.lines t where t.k=l.k) order by 1"""),
    Remerge("global_mean", "select id,price,avg(price) as av from o.lines having price>avg(price) order by 1",
        reference_sql="""select id,price,(select avg(price) from o.lines) from o.lines
            where price>(select avg(price) from o.lines) order by 1"""),
    Remerge("share", """select id,k,qty/sum(qty) as qty from o.lines
        where ship>40 group by k order by 1""",
        reference_sql="""select id,k,qty*1.0/sum(qty) over (partition by k)
            from o.lines where ship>40 order by 1"""),
)


COMPLEX_PERF = (
    Case("range_count", """select l.id,(select count(*) from o.edges e where e.oid=l.oid and
        e.weight>l.qty) as n from o.lines l order by 1"""),
    Case("mixed_on", """select l.id,e.oid,e.seq from o.lines l left join o.edges e on l.oid=e.oid
        and e.weight>l.qty order by 1,2,3"""),
    Case("set_groups", """select k,count(distinct id) as n from o.lines group by k union all select
        k,count(*) as n from o.edges group by k order by 1,2"""),
    Case("case_exists", """select l.id,case when exists (select 1 from o.edges e where e.oid=l.oid
        and e.weight>l.qty) then 1 else 0 end as hit from o.lines l order by 1"""),
    Case("anti_having", """select l.id from o.lines l where not exists (select 1 from o.edges e
        where e.oid=l.oid group by e.oid having sum(e.weight)>l.qty) order by 1"""),
    Case("lookup_join", """select l.id,(select max(e.weight) from o.edges e join o.orders r on
        e.oid=r.oid where e.oid=l.oid and r.placed<l.ship) as w from o.lines l order by 1"""),
)

COMPLEX = COMPLEX_PERF + (
    Case("or_residual", """select l.id from o.lines l where exists (select 1 from o.edges e where
        e.oid=l.oid and (e.weight>l.qty or e.seq=2)) order by 1"""),
    Case("interval", """select l.id,(select max(r.priority) from o.orders r where r.placed between
        l.qty and l.ship) as hi from o.lines l order by 1"""),
    Case("grouped_in", """select l.id from o.lines l where l.oid in (select e.oid from o.edges e
        where e.weight>l.qty group by e.oid having count(*)>0) order by 1"""),
    Case("range_distinct", """select l.id,(select count(distinct e.weight) from o.edges e where
        e.oid=l.oid and e.weight>=l.flag) as n from o.lines l order by 1"""),
    Case("group_result", """select l.k,count(*) as n,(select max(r.price) from o.lines r where
        r.k=l.k and r.qty>l.k) as p from o.lines l group by l.k order by 1"""),
    Case("two_scopes", """select l.id from o.lines l where exists(select 1 from o.orders r where
        r.oid=l.oid and exists (select 1 from o.edges e where e.oid=r.oid and e.weight>l.qty))
        order by 1"""),
    Case("cross_filter", """select l.id,r.oid from o.lines l cross join o.orders r where l.id<5 and
        r.placed>10 order by 1,2"""),
    Case("running_mean", """select l.id from o.lines l where l.price>(select avg(r.price) from
        o.lines r where r.k=l.k and r.id<=l.id) order by 1"""),
    Case("disjunction", """select l.id from o.lines l where exists (select 1 from o.edges e where
        e.k=l.k or (e.oid=l.oid and e.seq=2)) order by 1"""),
    Case("empty_group", """select l.id,(select count(*) from o.edges e where e.oid=l.oid group by
        e.oid having count(*)>1) as n from o.lines l order by 1"""),
    Case("union_desc", """select k from o.lines where k<10 union select seq from o.edges order by 1
        desc"""),
    Case("union_all", """select k from o.lines where k<10 union all select seq from o.edges order
        by 1 desc"""),
    Case("intersect", """select k,flag from o.lines intersect select k,seq from o.edges order by
        1,2"""),
    Case("except_keys", """select k from o.lines except select k from o.edges where weight>5 order
        by 1"""),
    Case("set_inline", """select t.k,count(*) as n from (select k from o.lines union all select k
        from o.edges) t group by t.k order by 1"""),
    Case("char_union", """select k,tag as txt from o.lines union select k,code from o.edges order
        by 1,2""", (1,)),
    Case("case_column", """select id,case when qty>4 then price else qty end as c from o.lines
        order by 1"""),
    Case("case_sum", """select k,sum(case when qty>5 then price else 0 end) as s from o.lines group
        by k order by 1"""),
    Case("case_group", """select k,case when max(price)>500 then sum(qty) else count(*) end as s
        from o.lines group by k order by 1"""),
    Case("calc_filter", """select id, qty*2 as dbl from o.lines where calculated dbl > 10 order by
        1"""),
    Case("case_param", """select l.id,(select sum(case when e.weight>l.qty then 1 else 0 end) from
        o.edges e where e.oid=l.oid) as n from o.lines l order by 1"""),
    Case("in_expression", """select l.id from o.lines l where l.oid+1 in (select r.oid from
        o.orders r where r.priority>0) order by 1"""),
    Case("distinct_stats", """select k,count(distinct qty) as n,sum(distinct qty) as s,avg(distinct
        qty) as av,sum(distinct amt) as t,count(*) as nr from o.lines group by k order by 1"""),
    Case("char_param", """select l.id,(select r.tag from o.lines r where r.id=l.id and r.qty>l.flag) as
        t from o.lines l order by 1""", (1,)),
)

# The ordinary interpreter lacks several of these combinations. Use
# SQLite directly and require both shared plans. FULL needs SQLite 3.39.
ENGINE_ONLY = (
    Case("late_lookup", """select l.k,sum(l.qty) as s from o.lines l group by l.k having
        sum(l.qty)>(select count(*) from o.edges e where e.k=l.k) order by 1"""),
    Case("correlated_in_expr", """select l.id from o.lines l where mod(l.id,41) in (select e.k from
        o.edges e where e.oid=l.oid) order by 1"""),
    Case("union_in", """select l.id from o.lines l where l.k in (select e.k from o.edges e where
        e.seq=2 union select r.priority from o.orders r) order by 1"""),
    Case("calc_order", """select id,case when qty>7 then price else 0 end as pay from o.lines order
        by case when calculated pay>10 then 0 else 1 end,1"""),
    Case("membership_having", """select l.k,count(*) as n from o.lines l group by l.k having
        count(*) in (select r.placed from o.orders r) order by 1"""),
    Case("mixed_full", """select l.id,e.oid,e.seq from o.lines l full join o.edges e on l.oid=e.oid
        and e.weight>l.qty order by 1,2,3"""),
)


@dataclass(frozen=True, kw_only=True)
class Range(Case):
    # Fast independent reference for a potentially quadratic subquery.
    reference_sql: str


RANGE_PERF = (
    Range("less_count", """select l.id,(select count(*)
        from o.lines r where r.id<l.id) as n from o.lines l order by 1""",
        reference_sql="select id,id-1 from o.lines order by 1"),
    Range("range_avg", """select l.id,(select avg(r.price)
        from o.lines r where l.id>=r.id) as av from o.lines l order by 1""",
        reference_sql="select id,avg(price) over (order by id rows unbounded preceding) from o.lines order by 1"),
    Range("bounded_max", """select l.id,(select max(r.qty)
        from o.lines r where r.id between l.id-50 and l.id) as m from o.lines l order by 1""",
        reference_sql="select id,max(qty) over (order by id rows 50 preceding) from o.lines order by 1"),
    Range("partition_sum", """select l.id,(select sum(r.price)
        from o.lines r where r.k=l.k and r.id<=l.id) as s from o.lines l order by 1""",
        reference_sql="select id,sum(price) over (partition by k order by id rows unbounded preceding) from o.lines order by 1"),
    Range("greater_exists", """select l.id from o.lines l where exists (select 1
        from o.lines r where r.id>l.id) order by 1""",
        reference_sql="select id from o.lines where id<(select max(id) from o.lines) order by 1"),
)

# The ordinary interpreter cannot evaluate every ON and set subquery.
# Require both engine modes and compare to SQLite on the shared subset.
RANGE_CASES = RANGE_PERF + (
    Case("on_exists", """select l.id,e.seq from o.lines l left join o.edges e on e.oid=l.oid and exists
        (select 1 from o.orders r where r.oid=l.oid and r.priority>e.seq) order by 1,2"""),
    Case("on_scalar", """select l.id,e.seq from o.lines l join o.edges e on e.oid=l.oid and e.weight>(select avg(r.qty) from o.lines r where r.oid=l.oid) order by 1,2"""),
    Case("sort_scalar", """select l.id from o.lines l order by
        (select count(*) from o.lines r where r.id>l.id),1"""),
    Case("sliding_count", """select l.id,(select count(*) from o.lines r where r.id>=l.id-5 and r.id<l.id+3) as n from o.lines l order by 1"""),
    Case("ties_lt", """select l.id,(select count(*) from o.lines r where l.qty>r.qty) as n from o.lines l order by 1"""),
    Case("ties_min", """select l.id,(select min(r.amt) from o.lines r where l.qty<=r.qty and l.ship>r.qty) as m from o.lines l order by 1"""),
    Case("count_nonmissing", """select l.id,(select count(r.amt) from o.lines r where r.qty>=l.qty) as n from o.lines l order by 1"""),
    Case("sum_prefix", """select l.id,(select sum(r.price) from o.lines r where r.qty>=l.qty and r.oid=l.oid) as n from o.lines l order by 1"""),
    Case("text_less", """select l.id,(select count(*) from o.lines r where r.tag<l.tag) as n from o.lines l order by 1"""),
    Case("or_range", """select l.id,(select count(*) from o.lines r where r.qty>l.qty and (r.ship<l.ship or l.id=r.id)) as n from o.lines l order by 1"""),
    Case("outer_union_in", """select l.id from o.lines l where l.k in
        (select r.k from o.lines r where r.id<l.id
        union select e.seq from o.edges e where e.oid=l.oid) order by 1"""),
    Case("anti_set", """select l.id from o.lines l where exists
        (select r.k from o.lines r where r.id<l.id except select e.k from o.edges e) order by 1"""),
    Case("outer_intersect", """select l.id from o.lines l where l.k in
        (select r.k from o.lines r where r.id<=l.id
        intersect select e.k from o.edges e where e.seq>l.flag) order by 1"""),
    Case("scalar_union", """select l.id,(select r.id from o.lines r where r.id=l.id
        union select r.id from o.lines r where r.id=l.id) as v from o.lines l order by 1"""),
    Case("on_in", """select l.id,e.seq from o.lines l left join o.edges e on l.oid=e.oid and e.k in
        (select r.k from o.lines r where r.qty>=l.qty) order by 1,2"""),
    Case("case_in", """select l.id,case when l.k in
        (select r.k from o.lines r where r.qty>l.qty) then 1 else 0 end as hit from o.lines l order by 1"""),
    Case("calculated_group", """select mod(id,7) as bucket,count(*) as n from o.lines
        where calculated bucket>=2 group by calculated bucket order by 1"""),
)


SCALE = (
    Remerge("many_keys", """select id,oid,count(distinct qty) as q,count(distinct amt) as n
        from o.lines group by oid order by 1""",
        reference_sql="""select id,l.oid,t.q,t.n from o.lines l join
            (select oid,count(distinct qty) q,count(distinct amt) n from o.lines group by oid) t
            on l.oid=t.oid order by 1"""),
    Case("big_lookup", """select a.id,(select b.tag from o.lines b where b.id=a.id) as txt
        from o.lines a where a.id in (select id from o.lines where k>3) order by 1""", (1,)),
    Case("mixed", """select l.k,count(distinct l.oid) as n from o.lines l where exists
        (select 1 from o.orders e where e.oid=l.oid and e.priority>1) group by l.k
        having count(distinct l.oid)>(select min(price) from o.lines) order by 1"""),
)


def generated_range(seed, index):
    rng = random.Random(f"range/{seed}/{index}")
    choose = rng.choice
    name = f"range-{seed}-{index}"
    key = choose(["id", "qty", "ship"])
    op = choose(["<", ">", "<=", ">="])
    value = choose(["count(*)", "max(r.amt)", "sum(r.qty)", "avg(r.price)"])
    prefix = choose(["", "r.k=l.k and ", "r.flag=l.flag and "])
    return Case(name, f"""select l.id,(select {value} from o.lines r where
        {prefix}r.{key}{op}l.{key}) as result from o.lines l order by 1""")


def generated(seed, index):
    """Independent substreams allow a single case to be replayed in isolation."""
    rng = random.Random(f"{seed}/{index}")
    choose = rng.choice
    name = f"seed-{seed}-{index}"
    if index % 8 == 5:
        key = choose(["k", "flag", "oid", "status"])
        val = choose(["price", "qty", "ship"])
        limit = rng.randint(3, 50)
        return Remerge(name, f"""select id,{key},{val},max({val}) as top from o.lines
            where ship>{limit} group by {key} having {val}=max({val}) order by 1""",
            reference_sql=f"""select id,{key},{val},top from (select id,{key},{val},
                max({val}) over (partition by {key}) as top from o.lines where ship>{limit})
                where {val}=top order by 1""")
    if index % 8 == 7:
        cut = rng.randrange(20) if index % 16 == 7 else choose(["l.qty", "l.flag", "l.qty+l.status"])
        op = choose(["exists", "not exists"])
        col = choose(["l.amt", "l.id", "l.tag", "l.price"])
        return Case(name, f"""select l.k,count(distinct {col}) as n from o.lines l
            where {op} (select 1 from o.edges e where e.oid=l.oid and e.weight>{cut})
            group by l.k order by 1""")
    keys = ["l.oid", "l.k", "l.flag", "l.status", "l.qty", f"mod(l.id,{rng.randint(2, 29)})"]
    measures = ["l.qty", "l.price*(1-l.disc)", "l.amt", "l.qty*l.price"]
    filters = [f"l.ship between {rng.randrange(31)} and {rng.randrange(35, 101)}",
               f"l.price>{rng.randrange(1000)}", "l.tag='A'", "l.amt is not null",
               f"l.k in (0,2,{rng.randint(3, 16)})", "l.amt is null"]
    source = "o.lines l"
    joins = rng.randrange(4)
    if joins:
        on = choose(["l.oid=e.oid", "l.oid=e.oid and l.tag=e.code",
                     "l.oid=e.oid and l.k=e.k"])
        source += f" {choose(['inner', 'left'])} join o.edges e on {on}"
        keys += ["e.seq", "e.weight"]
        measures += ["e.weight", "l.qty*e.weight"]
        filters += ["e.weight is null", "e.seq=1", "e.weight>3"]
    if joins >= 2:
        source += f" {choose(['inner', 'left'])} join o.orders r on l.oid=r.oid"
        keys += ["r.priority", "r.cid"]
        measures += ["r.placed"]
        filters += ["r.priority>1"]
    if joins == 3:
        source += " join o.buyers b on r.cid=b.cid"
        keys += ["b.segment"]
        filters += ["b.segment=1"]
    where = choose(filters)
    if rng.randrange(2):
        where += f" {choose(['and', 'or'])} {choose(filters)}"
    cols = rng.sample(keys, rng.randint(1, 4))
    fields = [f"{col} as key{i}" for i, col in enumerate(cols)]
    prefix = ""
    tail = ""
    if index % 4 < 2:
        fields.append("count(*) as nr")
        for i, arg in enumerate(rng.sample(measures, rng.randint(1, 3))):
            fields.append(f"{choose(['avg','sum','max','min','count'])}({arg}) as m{i}")
        group = cols if rng.randrange(2) else list(map(str, range(1, len(cols)+1)))
        having = choose([f"calculated nr>={rng.randint(1, 5)}", "count(l.amt)>0",
                         "max(l.price)>350", "min(l.qty)<=5 or count(*)>2",
                         "sum(l.amt) is null", "count(*)>=1"])
        tail = f" group by {','.join(group)} having {having}"
    elif index % 4 == 2:
        prefix = "distinct "
    else:
        fields += [f"{choose(measures)} as v", "l.id as lineid"]
    order = list(range(1, len(fields)+1))
    rng.shuffle(order)
    terms = [str(i) + choose(["", " desc"]) for i in order]
    sql = (f"select {prefix}{','.join(fields)} from {source} where {where}"
           f"{tail} order by {','.join(terms)}")
    return Case(name, sql)
