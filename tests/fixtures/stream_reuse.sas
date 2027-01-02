%put C09 VERSION &sysvlong4;
data work.os09src;
 length id k 8 tag $8;
 input id k tag $;
cards;
1 2 red
2 1 blue
3 2 green
4 . blank
5 7 red
;
run;
proc sql;
 create table work.os09j as
 select l.id, a.tag as ta, b.tag as tb
 from work.os09src l
 left join work.os09src a on a.k=l.k
 left join work.os09src b on b.k=l.id
 order by 1,2,3;
 create table work.os09v as
 select a.id, a.tag as ta,b.label as tb
 from (select id,tag from work.os09src) a
 inner join (select id,tag as label from work.os09src) b
 on a.id=b.id order by 1;
 create table work.os09p as
 select id from work.os09src where tag in (select tag from work.os09src)
 and 'pink' not in (select tag from work.os09src) order by 1;
 create table work.os09u as
 select k,tag from work.os09src union all select k,tag from work.os09src
 order by 1,2;
 create table work.os09f as
 select id from work.os09src where k=2 union all select id from work.os09src where k=7
 order by 1;
quit;
data _null_; set work.os09j; put 'C09 JOIN ' id= ta= tb=; run;
data _null_; set work.os09v; put 'C09 VIEW ' id= ta= tb=; run;
data _null_; set work.os09p; put 'C09 IN ' id=; run;
data _null_; set work.os09u; put 'C09 SET ' k= tag=; run;
data _null_; set work.os09f; put 'C09 FILTER ' id=; run;
